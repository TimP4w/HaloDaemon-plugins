-- SPDX-License-Identifier: GPL-2.0-or-later

return function(api)
local bytes, feature, unknown_value, confirm = api.bytes, api.feature, api.unknown_value, api.confirm
local sender, WHEEL = api.sender, api.synthetic.wheel

local SMARTSHIFT, SMARTSHIFT_ENHANCED = 0x2110, 0x2111
local THUMBWHEEL = 0x2150
local CROWN = 0x4600
local FREE_SPIN, RATCHET = 1, 2
local NEVER_DISENGAGE = 0xff

local function has(dev, code) return dev.hidpp.features[code] ~= nil end

local function clamp(value, min, max) return math.max(min, math.min(max, value)) end

local remembered = {}

local function unit_key(dev)
  return dev.hidpp.unit_id or string.format("%s:%02x", tostring(dev.match.pid), dev.hidpp.devnum)
end

local function decode_smartshift(dev, state, reply)
  local mode = reply:byte(1) or 0
  if mode ~= FREE_SPIN and mode ~= RATCHET then unknown_value(dev, "SmartShift mode", mode) end
  state.mode, state.threshold = mode, reply:byte(2) or 0
  if state.enhanced then state.torque = reply:byte(3) or 0 end
end

local function read_smartshift(dev, state)
  decode_smartshift(dev, state, feature(dev, state.code, state.enhanced and 0x10 or 0x00))
end

local function write_smartshift(dev, state, change)
  local before = { mode = state.mode, threshold = state.threshold, torque = state.torque }
  local reply = feature(dev, state.code, state.enhanced and 0x20 or 0x10,
    bytes(change.mode or 0, change.threshold or 0, change.torque or 0))
  decode_smartshift(dev, state, reply)
  for field, value in pairs(change) do confirm("SmartShift " .. field, value, before[field], state[field]) end
  local memory = remembered[unit_key(dev)] or {}
  for field in pairs(change) do memory[field] = state[field] end
  remembered[unit_key(dev)] = memory
end

local function reapply_smartshift(dev, state)
  local memory = remembered[unit_key(dev)]
  if not memory then return end
  local change = {}
  for field, value in pairs(memory) do
    if state[field] ~= value then change[field] = value end
  end
  if next(change) then write_smartshift(dev, state, change) end
end

local smartshift = {
  probe = function(dev, declare, handle)
    local enhanced = has(dev, SMARTSHIFT_ENHANCED)
    if not enhanced and not has(dev, SMARTSHIFT) then return end
    local state = { code = enhanced and SMARTSHIFT_ENHANCED or SMARTSHIFT, enhanced = enhanced }
    if enhanced then
      state.tunable = ((feature(dev, SMARTSHIFT_ENHANCED, 0x00):byte(1) or 0) & 0x01) ~= 0
    end
    read_smartshift(dev, state)
    local ok, err = pcall(reapply_smartshift, dev, state)
    if not ok then log("logitech: SmartShift was not re-applied: " .. tostring(err), "debug") end
    dev.smartshift = state
    declare("booleans", { key = "smartshift_ratchet", label = "Ratchet Mode", category = "Scroll Wheel" })
    handle("smartshift_ratchet", function(d, value)
      write_smartshift(d, d.smartshift, { mode = value and RATCHET or FREE_SPIN })
    end)
    local threshold = clamp(state.threshold, 1, NEVER_DISENGAGE)
    declare("ranges", { key = "smartshift_threshold", label = "SmartShift Threshold", min = 1,
      max = NEVER_DISENGAGE, step = 1, default = threshold, end_label = "Always ratchet",
      category = "Scroll Wheel" }, threshold)
    handle("smartshift_threshold", function(d, value)
      write_smartshift(d, d.smartshift, { threshold = clamp(math.floor(value + 0.5), 1, NEVER_DISENGAGE) })
    end)
    if state.tunable then
      local torque = clamp(state.torque, 1, 100)
      declare("ranges", { key = "smartshift_torque", label = "Ratchet Force", min = 1, max = 100, step = 1,
        default = torque, category = "Scroll Wheel" }, torque)
      handle("smartshift_torque", function(d, value)
        write_smartshift(d, d.smartshift, { torque = clamp(math.floor(value + 0.5), 1, 100) })
      end)
    end
  end,
  booleans = function(dev, out)
    local state = dev.smartshift
    if not state then return end
    local before = state.mode
    local ok = pcall(read_smartshift, dev, state)
    local memory = remembered[unit_key(dev)]
    if ok and memory and memory.mode and state.mode ~= before then memory.mode = state.mode end
    out[#out + 1] = { key = "smartshift_ratchet", value = state.mode == RATCHET }
  end,
  status = function(dev, status)
    local state = dev.smartshift
    if not state then return end
    status.ranges.smartshift_threshold = clamp(state.threshold, 1, NEVER_DISENGAGE)
    if state.tunable then status.ranges.smartshift_torque = clamp(state.torque, 1, 100) end
  end,
}

local function read_thumbwheel(dev, state)
  local reply = feature(dev, THUMBWHEEL, 0x10)
  local mode = reply:byte(1) or 0
  if mode > 1 then unknown_value(dev, "thumb wheel reporting mode", mode) end
  state.diverted, state.inverted = mode == 1, ((reply:byte(2) or 0) & 0x01) ~= 0
end

local function write_thumbwheel(dev, field, value)
  local state = dev.thumbwheel
  local target = { diverted = state.diverted, inverted = state.inverted }
  target[field] = value
  feature(dev, THUMBWHEEL, 0x20, bytes(target.diverted and 1 or 0, target.inverted and 1 or 0, 0))
  read_thumbwheel(dev, state)
  confirm("thumb wheel setting", value, nil, state[field])
end

local SINGLE_TAP = 0x08
local ROTATION_STATES = { [0] = "inactive", [1] = "start", [2] = "active", [3] = "stop" }

local function be16(reply, i) return ((reply:byte(i) or 0) << 8) | (reply:byte(i + 1) or 0) end

local function repeated(cid, count, out)
  for _ = 1, count do out[#out + 1] = cid end
  return out
end

local function thumbwheel_input(dev, report)
  local state = dev.thumbwheel
  if not state or not state.diverted or sender(dev, report) ~= dev.hidpp.devnum then return nil end
  if report:byte(3) ~= dev.hidpp.features[THUMBWHEEL] or report:byte(4) ~= 0x00 then return nil end
  local raw = be16(report, 5)
  local rotation = raw >= 0x8000 and raw - 0x10000 or raw
  local phase = api.known(dev, "thumb wheel rotation status", ROTATION_STATES, report:byte(9) or 0, "active")
  if phase == "start" then state.remainder = 0 end
  local total = (state.remainder or 0) + rotation * state.native
  local notches = total >= 0 and total // state.resolution or -((-total) // state.resolution)
  state.remainder = total - notches * state.resolution
  local clicked = {}
  local positive = state.positive_right and WHEEL.right or WHEEL.left
  local negative = state.positive_right and WHEEL.left or WHEEL.right
  repeated(notches > 0 and positive or negative, math.abs(notches), clicked)
  if state.tap and phase == "inactive" and ((report:byte(10) or 0) & SINGLE_TAP) ~= 0 then
    clicked[#clicked + 1] = WHEEL.tap
  end
  if #clicked == 0 then return nil end
  return { pressed = {}, released = {}, clicked = clicked }
end

local thumbwheel = {
  probe = function(dev, declare, handle)
    if not has(dev, THUMBWHEEL) then return end
    local info = feature(dev, THUMBWHEEL, 0x00)
    local state = { native = be16(info, 1), resolution = be16(info, 3),
      positive_right = ((info:byte(5) or 0) & 0x01) ~= 0, tap = ((info:byte(6) or 0) & SINGLE_TAP) ~= 0 }
    if state.native == 0 or state.resolution == 0 then
      unknown_value(dev, "thumb wheel resolution", state.resolution)
      state.native, state.resolution = 1, 1
    end
    read_thumbwheel(dev, state)
    dev.thumbwheel = state
    declare("booleans", { key = "thumbwheel_invert", label = "Thumb Wheel Direction", category = "Thumb Wheel" })
    declare("booleans", { key = "thumbwheel_diversion", label = "Thumb Wheel Diversion", category = "Thumb Wheel" })
    handle("thumbwheel_invert", function(d, value) write_thumbwheel(d, "inverted", value) end)
    handle("thumbwheel_diversion", function(d, value) write_thumbwheel(d, "diverted", value) end)
  end,
  booleans = function(dev, out)
    local state = dev.thumbwheel
    if not state then return end
    out[#out + 1] = { key = "thumbwheel_invert", value = state.inverted }
    out[#out + 1] = { key = "thumbwheel_diversion", value = state.diverted }
  end,
  buttons = function(dev, out)
    local state = dev.thumbwheel
    if not state then return end
    out[#out + 1] = { cid = WHEEL.left, label = "Thumb Wheel Left", divertable = true, group = 0 }
    out[#out + 1] = { cid = WHEEL.right, label = "Thumb Wheel Right", divertable = true, group = 0 }
    if state.tap then out[#out + 1] = { cid = WHEEL.tap, label = "Thumb Wheel Tap", divertable = true, group = 0 } end
  end,
  input = thumbwheel_input,
  close = function(dev)
    local state = dev.thumbwheel
    if state and state.diverted then feature(dev, THUMBWHEEL, 0x20, bytes(0, state.inverted and 1 or 0, 0)) end
  end,
}

local function read_crown(dev, state)
  local ratchet = feature(dev, CROWN, 0x10):byte(2) or 0
  if ratchet ~= FREE_SPIN and ratchet ~= RATCHET then unknown_value(dev, "crown ratchet mode", ratchet) end
  state.ratchet = ratchet == RATCHET
end

local crown = {
  probe = function(dev, declare, handle)
    if not has(dev, CROWN) then return end
    if ((feature(dev, CROWN, 0x00):byte(1) or 0) & 0x04) == 0 then return end
    local state = {}
    read_crown(dev, state)
    dev.crown = state
    declare("booleans", { key = "crown_ratchet", label = "Crown Ratchet", category = "Crown" })
    handle("crown_ratchet", function(d, value)
      feature(d, CROWN, 0x20, bytes(0, value and RATCHET or FREE_SPIN, 0, 0, 0))
      read_crown(d, d.crown)
      confirm("crown ratchet mode", value, nil, d.crown.ratchet)
    end)
  end,
  booleans = function(dev, out)
    if dev.crown then out[#out + 1] = { key = "crown_ratchet", value = dev.crown.ratchet } end
  end,
}

return { settings = { smartshift, thumbwheel, crown } }
end
