-- SPDX-License-Identifier: GPL-2.0-or-later
-- SPDX-FileCopyrightText: 2012-2013 Daniel Pavel
-- SPDX-FileCopyrightText: 2014-2024 Solaar Contributors <https://pwr-solaar.github.io/Solaar/>
-- HID++2 programmable-control discovery, diversion, and button events.

return function(api)
local bytes, request, feature = api.bytes, api.request, api.feature
local DIRECT, sender, spy_button = api.direct, api.sender, api.spy_button
local REPROG_CONTROLS_V4 = api.reprog_controls_v4
local GKEY, MOUSE_BUTTON_SPY = api.gkey, api.mouse_button_spy
local FKC, CONTROL_LIST = api.full_key_customization, api.control_list
local fkc, write_fkc_presets = api.fkc, api.write_fkc_presets
local PERSISTENT_REMAP, synthetic, is_synthetic, confirm = api.persistent_remap, api.synthetic, api.is_synthetic, api.confirm
local CONTROLS = halod.require("lib.hidpp2.controls")
local RAW_XY, VIRTUAL = 0x01, 0x80
local GESTURE_FLAGS = 0x33
local CURRENT_HOST = 0xff
local GESTURE_THRESHOLD = 50

local function be16(reply, i) return ((reply:byte(i) or 0) << 8) | (reply:byte(i + 1) or 0) end
local function signed16(value) return value >= 0x8000 and value - 0x10000 or value end

local SPY_SLOT_NAMES = { [0] = "Left Click", [1] = "Right Click", [2] = "Middle Click", [3] = "Back" }

local function action_is_native(action)
  return not action or action.type == nil or action.type == "native"
end

local function remap_buttons(dev)
  local state = dev.hidpp
  local features, devnum = state.features, state.devnum
  local buttons, backend, gesture_cid = {}, nil, nil
  local reprog = features[REPROG_CONTROLS_V4]
  if reprog then
    backend = "reprog"
    local count = request(dev, devnum, reprog, 0x00):byte(1) or 0
    local raw_xy, virtual_raw_xy
    for i = 0, count - 1 do
      local info = request(dev, devnum, reprog, 0x10, bytes(i))
      local hi, lo, _, _, flags, _, group, _, more = info:byte(1, 9)
      if hi and lo and flags and (flags & 0x20) ~= 0 then
        local cid = (hi << 8) | lo
        local label = CONTROLS[cid] or string.format("Button 0x%04X", cid)
        buttons[#buttons + 1] = { cid = cid, label = label, divertable = true, group = group or 0 }
        if ((more or 0) & RAW_XY) ~= 0 then
          if (flags & VIRTUAL) == 0 then raw_xy = raw_xy or cid else virtual_raw_xy = virtual_raw_xy or cid end
        end
      end
    end
    gesture_cid = raw_xy or virtual_raw_xy
  elseif features[GKEY] then
    backend = "gkey"
    local count = request(dev, devnum, features[GKEY], 0x00):byte(1) or 0
    for i = 1, math.min(count, 16) do buttons[#buttons + 1] = { cid = i, label = "G" .. i, divertable = true, group = 0 } end
  elseif features[MOUSE_BUTTON_SPY] then
    backend = "spy"
    local labels = dev.profile.buttons
    local count = 0
    if not labels then count = math.min(request(dev, devnum, features[MOUSE_BUTTON_SPY], 0x00):byte(1) or 0, 16) end
    for cid = 1, 16 do
      local button = spy_button(cid)
      local label = labels and labels[cid]
      if not labels and button <= count then label = SPY_SLOT_NAMES[button - 1] or ("Button " .. button) end
      if label then buttons[#buttons + 1] = { cid = cid, label = label, divertable = true, group = 0 } end
    end
  elseif features[FKC] and features[CONTROL_LIST] then
    backend = "fkc"
    local index = {}
    for i, cid in ipairs(fkc.control_list(dev)) do
      if cid ~= 0 and not index[cid] then
        index[cid] = i - 1
        buttons[#buttons + 1] = { cid = cid, label = CONTROLS[cid] or string.format("Key 0x%04X", cid),
          divertable = true, group = 0 }
      end
    end
    dev.fkc = { index = index, cids = {} }
    for cid, cidx in pairs(index) do dev.fkc.cids[cidx] = cid end
  elseif features[PERSISTENT_REMAP] then
    backend = "persistent"
    local count = feature(dev, PERSISTENT_REMAP, 0x10):byte(1) or 0
    for i = 0, count - 1 do
      local reply = feature(dev, PERSISTENT_REMAP, 0x20, bytes(i, CURRENT_HOST, 0))
      local cid = ((reply:byte(1) or 0) << 8) | (reply:byte(2) or 0)
      if cid ~= 0 then
        buttons[#buttons + 1] = { cid = cid, label = CONTROLS[cid] or string.format("Button 0x%04X", cid),
          divertable = true, group = 0 }
      end
    end
  end
  dev.remap = { backend = backend, buttons = buttons, base = {}, shifted = {}, layer = false, previous = {},
    gesture_cid = gesture_cid }
  if backend == "spy" then
    local ok, reply = pcall(request, dev, devnum, features[MOUSE_BUTTON_SPY], 0x30)
    if ok and #reply >= 16 then
      local table_ = {}
      for i = 1, 16 do table_[i] = reply:byte(i) end
      dev.remap.spy_table = table_
    end
  end
  return buttons
end

-- A button's native output is suppressed while its action on the current
-- layer is non-native: base mappings always, shifted mappings only while the
-- global layer shift is held. Reporting stays on while anything is mapped.
local function suppressed(remap, cid)
  return remap.base[cid] or (remap.layer and remap.shifted[cid]) or false
end

local function any_mapped(remap)
  return next(remap.base) ~= nil or next(remap.shifted) ~= nil
end

local layer_rows, write_persistent, gesture_motion, gesture_button


local function persistent_action(action)
  if type(action) == "table" and action.type == "scroll" then
    local clicks = math.floor(action.clicks or 0) & 0xffff
    return action.axis == "horizontal" and 0x06 or 0x05, clicks
  end
  local row = fkc.native_row(action)
  if row and row.opcode == fkc.OP_DISABLE then return 0x00, 0 end
  if row and row.opcode == fkc.OP_MOUSE then return 0x02, row.params end
  if row and row.opcode == fkc.OP_CONSUMER then return 0x07, row.params end
  error("this device stores only disable, mouse button, scroll and media key actions", 0)
end

local function read_persistent(dev, cid)
  local reply = feature(dev, PERSISTENT_REMAP, 0x30, bytes(cid >> 8, cid & 0xff, CURRENT_HOST))
  return { action = reply:byte(4) or 0, value = be16(reply, 5), remapped = ((reply:byte(8) or 0) & 0x01) ~= 0 }
end

write_persistent = function(dev, cid, base, shifted)
  local remap = dev.remap
  if not action_is_native(shifted) then error("this device stores one action per control, without a shifted layer", 0) end
  if action_is_native(base) then
    feature(dev, PERSISTENT_REMAP, 0x50, bytes(cid >> 8, cid & 0xff, CURRENT_HOST))
    confirm("default action", false, nil, read_persistent(dev, cid).remapped)
    remap.base[cid] = nil
    return
  end
  local action, value = persistent_action(base)
  feature(dev, PERSISTENT_REMAP, 0x40, bytes(cid >> 8, cid & 0xff, CURRENT_HOST, action, value >> 8, value & 0xff, 0))
  local stored_action = read_persistent(dev, cid)
  if stored_action.action ~= action or stored_action.value ~= value then
    error("the device kept another action for this control", 0)
  end
  remap.base[cid] = true
end

-- Remap table entry n-1 is the HID button physical button n reports; 0
-- suppresses the native report while the spy event still fires.
local function write_spy_table(dev)
  local remap = dev.remap
  if not remap.spy_table then return end
  local out = {}
  for i, value in ipairs(remap.spy_table) do out[i] = value end
  for cid in pairs(remap.base) do out[spy_button(cid)] = out[spy_button(cid)] and 0 end
  if remap.layer then
    for cid in pairs(remap.shifted) do out[spy_button(cid)] = out[spy_button(cid)] and 0 end
  end
  feature(dev, MOUSE_BUTTON_SPY, 0x40, bytes(table.unpack(out)))
end

-- The firmware keeps one preset per layer, so the base and shifted actions
-- go to separate files and the layer is switched on the device. Returns the
-- rows of each layer by control-list index, nil for a layer without any.
layer_rows = function(dev)
  local remap, out = dev.remap, {}
  for layer, actions in pairs({ [fkc.LAYER_BASE] = remap.base, [fkc.LAYER_GSHIFT] = remap.shifted }) do
    for cid, action in pairs(actions) do
      local cidx, row = dev.fkc.index[cid], fkc.layer_row(action)
      if cidx and row then
        out[layer] = out[layer] or {}
        out[layer][cidx] = row
      end
    end
  end
  return out
end

-- The key whose base action shifts layers, if one is mapped.
local function layer_shift_cid(remap)
  for cid, action in pairs(remap.base) do
    if type(action) == "table" and action.type == "layer_shift" then return cid end
  end
end

local function gestures_on(dev, cid)
  return dev.gestures ~= nil and dev.gestures.on and dev.remap.gesture_cid == cid
end

local function write_divert(dev, cid, divert)
  local flags = gestures_on(dev, cid) and GESTURE_FLAGS or (divert and 0x03 or 0x02)
  local payload = { (cid >> 8) & 0xff, cid & 0xff, flags }
  for _ = 1, 13 do payload[#payload + 1] = 0 end
  feature(dev, REPROG_CONTROLS_V4, 0x30, bytes(table.unpack(payload)))
end

-- Push the backend state that changed between `before` (a snapshot of
-- suppressed cids and whether anything was mapped) and now.
local function sync(dev, before)
  local remap = dev.remap
  local had_any, any = before.any, any_mapped(remap)
  if remap.backend == "reprog" then
    for cid in pairs(before.cids) do
      local now = suppressed(remap, cid)
      if now ~= before.suppressed[cid] then write_divert(dev, cid, now) end
    end
  elseif remap.backend == "gkey" then
    if had_any ~= any then feature(dev, GKEY, 0x20, bytes(any and 1 or 0)) end
  elseif remap.backend == "spy" then
    if any and not had_any then feature(dev, MOUSE_BUTTON_SPY, 0x10) end
    local changed = had_any ~= any
    for cid in pairs(before.cids) do
      if suppressed(remap, cid) ~= before.suppressed[cid] then changed = true end
    end
    if changed then write_spy_table(dev) end
    if had_any and not any then feature(dev, MOUSE_BUTTON_SPY, 0x20) end
  elseif remap.backend == "fkc" then
    write_fkc_presets(dev, layer_rows(dev))
  end
end

-- What a mapping stores: the action itself where the backend writes rows for
-- it, otherwise just that the key is mapped. A native action stores nothing.
local function stored(remap, action)
  if action_is_native(action) then return nil end
  return remap.backend == "fkc" and action or true
end

local function same_row(a, b)
  local ra, rb = fkc.layer_row(a), fkc.layer_row(b)
  if ra == nil or rb == nil then return ra == rb end
  return ra.opcode == rb.opcode and (ra.params or 0) == (rb.params or 0)
    and (ra.flags or 0) == (rb.flags or 0) and (ra.action or 0) == (rb.action or 0)
end

local function snapshot(remap, cids)
  local out = { any = any_mapped(remap), cids = cids, suppressed = {} }
  for cid in pairs(cids) do out.suppressed[cid] = suppressed(remap, cid) end
  return out
end

local function restore(remap, saved)
  remap.base, remap.shifted, remap.layer = saved.base, saved.shifted, saved.layer
end

local function copy(t) local out = {}; for k, v in pairs(t) do out[k] = v end; return out end

local function set_mapping(dev, cid, base, shifted)
  local remap = assert(dev.remap, "remap unavailable")
  if is_synthetic(cid) then return end
  if remap.backend == "persistent" then return write_persistent(dev, cid, base, shifted) end
  base, shifted = stored(remap, base), stored(remap, shifted)
  if remap.backend == "fkc" then
    if same_row(remap.base[cid], base) and same_row(remap.shifted[cid], shifted) then return end
  elseif (remap.base[cid] or false) == (base or false) and (remap.shifted[cid] or false) == (shifted or false) then
    return
  end
  local saved = { base = copy(remap.base), shifted = copy(remap.shifted), layer = remap.layer }
  local before = snapshot(remap, { [cid] = true })
  remap.base[cid], remap.shifted[cid] = base, shifted
  local ok, err = pcall(sync, dev, before)
  if not ok then restore(remap, saved); error(err) end
end

local function set_layer(dev, active)
  local remap = dev.remap
  if not remap or remap.layer == active then return end
  -- A keyboard with layer presets switches layers in firmware.
  if remap.backend == "fkc" then remap.layer = active; return end
  local before = snapshot(remap, copy(remap.shifted))
  remap.layer = active
  sync(dev, before)
end

local function rearm(dev)
  local remap = dev.remap
  if not remap then return end
  remap.previous = {}
  if not any_mapped(remap) then return end
  local cids = copy(remap.base)
  for cid in pairs(remap.shifted) do cids[cid] = true end
  local before = { any = false, cids = cids, suppressed = {} }
  sync(dev, before)
end

local GESTURE = synthetic.gesture

local function swipe(dx, dy)
  local ax, ay = math.abs(dx), math.abs(dy)
  if math.max(ax, ay) < GESTURE_THRESHOLD then return nil end
  if ax >= 2 * ay then return dx > 0 and GESTURE.right or GESTURE.left end
  if ay >= 2 * ax then return dy > 0 and GESTURE.down or GESTURE.up end
end

gesture_motion = function(dev, packet_in)
  local state = dev.gestures
  if not state or not state.held or state.committed then return nil end
  state.dx = state.dx + signed16(be16(packet_in, 5))
  state.dy = state.dy + signed16(be16(packet_in, 7))
  local direction = swipe(state.dx, state.dy)
  if not direction then return nil end
  state.committed = true
  return { pressed = {}, released = {}, clicked = { direction } }
end

gesture_button = function(dev, held)
  local state = dev.gestures
  if not state or not state.on then return nil end
  if held and not state.held then
    state.held, state.dx, state.dy, state.committed = true, 0, 0, false
  elseif not held and state.held then
    state.held = false
    if not state.committed then return { GESTURE.tap } end
  end
end

local function button_events(dev, packet_in)
  local remap = dev.remap
  if not remap or not remap.backend or #packet_in < 4 then return nil end
  local devnum = dev.hidpp and dev.hidpp.devnum or dev.match.index or DIRECT
  if sender(dev, packet_in) ~= devnum then return nil end
  local sub, address = packet_in:byte(3), packet_in:byte(4)
  local current, clicked = {}, nil
  if remap.backend == "fkc" then
    if sub == dev.hidpp.features[FKC] then
      log(string.format("logitech: key customization event %s",
        (packet_in:sub(4):gsub(".", function(c) return string.format("%02x ", c:byte()) end))), "debug")
    end
    local pressed, layer = fkc.trigger_event(dev, packet_in)
    if not pressed then return nil end
    remap.held = remap.held or {}
    local held = {}
    for cidx in pairs(pressed) do
      local cid = dev.fkc.cids[cidx]
      local action = layer == fkc.LAYER_GSHIFT and remap.shifted[cid] or remap.base[cid]
      -- A key whose action the firmware performs itself is not the host's to
      -- act on again; disabled keys and the layer key are reported.
      if cid and not fkc.firmware_action(action) then held[cid] = true end
    end
    remap.held[layer] = held
    -- The host resolves a G-shift key through its own layer state, so the
    -- layer key is reported held while anything on that layer is.
    local seen, shift = {}, layer_shift_cid(remap)
    if shift and next(remap.held[fkc.LAYER_GSHIFT] or {}) then
      current[#current + 1] = shift; seen[shift] = true
    end
    for _, set in pairs(remap.held) do
      for cid in pairs(set) do
        if not seen[cid] then current[#current + 1] = cid; seen[cid] = true end
      end
    end
  elseif remap.backend == "persistent" then
    return nil
  else
    local reprog = remap.backend == "reprog" and sub == dev.hidpp.features[REPROG_CONTROLS_V4]
    if reprog and address == 0x10 then return gesture_motion(dev, packet_in) end
    if address ~= 0 then return nil end
    local expected = remap.backend == "reprog" and dev.hidpp.features[REPROG_CONTROLS_V4]
      or remap.backend == "gkey" and dev.hidpp.features[GKEY]
      or dev.hidpp.features[MOUSE_BUTTON_SPY]
    if sub ~= expected then return nil end
    if remap.backend == "reprog" then
      local gesture_held = false
      for pos = 5, math.min(#packet_in - 1, 12), 2 do
        local hi, lo = packet_in:byte(pos), packet_in:byte(pos + 1)
        local cid = hi and lo and ((hi << 8) | lo) or 0
        if cid ~= 0 and gestures_on(dev, cid) then gesture_held = true
        elseif cid ~= 0 then current[#current + 1] = cid end
      end
      clicked = gesture_button(dev, gesture_held)
    else
      local bits = (packet_in:byte(5) or 0) | ((packet_in:byte(6) or 0) << 8)
      for bit = 0, 15 do if (bits & (1 << bit)) ~= 0 then current[#current + 1] = bit + 1 end end
    end
  end
  local previous, pressed, released = remap.previous, {}, {}
  for _, cid in ipairs(current) do if not previous[cid] then pressed[#pressed + 1] = cid end end
  for cid in pairs(previous) do
    local found = false; for _, current_cid in ipairs(current) do if cid == current_cid then found = true; break end end
    if not found then released[#released + 1] = cid end
  end
  remap.previous = {}; for _, cid in ipairs(current) do remap.previous[cid] = true end
  return { pressed = pressed, released = released, clicked = clicked }
end

local function read_gestures(dev)
  local cid = dev.remap.gesture_cid
  local flags = feature(dev, REPROG_CONTROLS_V4, 0x20, bytes(cid >> 8, cid & 0xff, 0)):byte(3) or 0
  dev.gestures.on = (flags & 0x11) == 0x11
end

local function write_gestures(dev, on)
  local cid = dev.remap.gesture_cid
  local flags = on and GESTURE_FLAGS or (0x22 | (suppressed(dev.remap, cid) and 0x01 or 0))
  local payload = { cid >> 8, cid & 0xff, flags }
  for _ = 1, 13 do payload[#payload + 1] = 0 end
  feature(dev, REPROG_CONTROLS_V4, 0x30, bytes(table.unpack(payload)))
end

local gestures = {
  probe = function(dev, declare, handle)
    if not dev.remap or not dev.remap.gesture_cid then return end
    dev.gestures = { held = false }
    read_gestures(dev)
    declare("booleans", { key = "gestures", label = "Gestures", category = "Gestures" })
    handle("gestures", function(d, value)
      write_gestures(d, value)
      read_gestures(d)
      confirm("gesture reporting", value, nil, d.gestures.on)
      d.gestures.held = false
    end)
  end,
  booleans = function(dev, out)
    if dev.gestures then out[#out + 1] = { key = "gestures", value = dev.gestures.on } end
  end,
  buttons = function(dev, out)
    if not dev.gestures then return end
    for _, button in ipairs({ { GESTURE.up, "Gesture Up" }, { GESTURE.down, "Gesture Down" },
        { GESTURE.left, "Gesture Left" }, { GESTURE.right, "Gesture Right" }, { GESTURE.tap, "Gesture Tap" } }) do
      out[#out + 1] = { cid = button[1], label = button[2], divertable = true, group = 0 }
    end
  end,
  close = function(dev)
    if dev.gestures and dev.gestures.on then write_gestures(dev, false) end
  end,
}

return {
  setting = gestures,
  buttons = remap_buttons,
  set_mapping = set_mapping,
  set_layer = set_layer,
  rearm = rearm,
  events = button_events,
}
end
