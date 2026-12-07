-- SPDX-License-Identifier: GPL-2.0-or-later
-- Device-specific profiles and physical keyboard layouts for HID++2.

return function()

local G502X_LED_ORDER = { 3, 4, 8, 7, 6, 5, 2, 1 }
local G502X_BUTTONS = {
  [1] = "G9", [2] = "G8", [3] = "G7", [9] = "Left Click",
  [10] = "Right Click", [11] = "Wheel Center", [12] = "G4",
  [13] = "Thumb Trigger", [14] = "G5", [15] = "Wheel Left", [16] = "Wheel Right",
}
local G502_HERO_BUTTONS = {
  [1] = "G9", [9] = "Left Click", [10] = "Right Click", [11] = "Wheel Center",
  [12] = "G4", [13] = "G5", [14] = "Thumb Trigger", [15] = "G7", [16] = "G8",
}

local TEN_BAND_PRESETS = {
  { id = "flat", label = "Flat", bands = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } },
  { id = "fps", label = "FPS", bands = { 0, 0, -6, -5, -3, -2, -3, -3, -5, -6 } },
  { id = "moba", label = "MOBA", bands = { 0, -10, -11, 0, -2, -5, -3, -17, -3, 0 } },
  { id = "bass_boost", label = "Bass Boost", bands = { 0, 0, 0, 0, 0, -3, -4, -5, -6, -6 } },
  { id = "cinematic", label = "Cinematic", bands = { -3, -4, -5, -6, -6, -5, -6, 0, 0, 0 } },
  { id = "communications", label = "Communications", bands = { 0, -1, -1, 2, 4, 4, 4, 4, 2, 1 } },
}
local EQ_PRESETS = {
  { freqs = { 32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000 }, presets = TEN_BAND_PRESETS },
}

local function eq_presets(freqs)
  for _, set in ipairs(EQ_PRESETS) do
    if #set.freqs == #freqs then
      local same = true
      for i, hz in ipairs(set.freqs) do if freqs[i] ~= hz then same = false; break end end
      if same then return set.presets end
    end
  end
  return {}
end

local SPECIAL_ACTIONS = {
  [0x03] = function() return { type = "dpi_cycle", direction = "up" } end,
  [0x04] = function() return { type = "dpi_cycle", direction = "down" } end,
  [0x07] = function(p)
    local dpi = p.dpi[p.dpi_shift + 1]
    return dpi and { type = "momentary_dpi", dpi = dpi } or nil
  end,
}

-- MOUSE_BUTTON_SPY event bits are big-endian: physical button n is bit n-1 of
-- the u16, while cids here number the bytes little-endian (bit 8 = cid 9).
local function spy_button(cid) return ((cid - 1) ~ 8) + 1 end

local function onboard_defaults(p, buttons)
  local out = {}
  if not p then return out end
  for _, button in ipairs(buttons) do
    local binding = p.buttons[spy_button(button.cid)]
    local action = binding and binding.kind == "special" and SPECIAL_ACTIONS[binding.code]
    local base = action and action(p)
    if base then out[#out + 1] = { cid = button.cid, base = base, shifted = { type = "native" } } end
  end
  return out
end

local function device_profile(dev)
  local pid, wpid = dev.match.pid, dev.match.wpid
  if pid == 0xc095 or wpid == 0x4099 then
    return {
      led_order = G502X_LED_ORDER, buttons = G502X_BUTTONS, signature_name = "Pulsar Point",
      defaults = {
        { cid = 2, base = { type = "dpi_cycle", direction = "up" }, shifted = { type = "native" } },
        { cid = 3, base = { type = "dpi_cycle", direction = "down" }, shifted = { type = "native" } },
        { cid = 13, base = { type = "momentary_dpi", dpi = 400 }, shifted = { type = "native" } },
      } }
  elseif pid == 0xc08b then
    return { buttons = G502_HERO_BUTTONS,
      defaults = {
        { cid = 16, base = { type = "dpi_cycle", direction = "up" }, shifted = { type = "native" } },
        { cid = 15, base = { type = "dpi_cycle", direction = "down" }, shifted = { type = "native" } },
        { cid = 14, base = { type = "momentary_dpi", dpi = 400 }, shifted = { type = "native" } },
      } }
  elseif pid == 0xc352 or wpid == 0x40b0 then
    return { gkeys_on_function_row = true,
      extra_key_cells = {
        [150] = { col = 5.0, row = -1.5 }, [155] = { col = 11.0, row = -1.5 },
        [152] = { col = 12.0, row = -1.5 }, [154] = { col = 13.0, row = -1.5 },
        [153] = { col = 14.0, row = -1.5 },
      } }
  elseif pid == 0xc356 or wpid == 0x40b5 then
    -- Vendor LEDs: logo, G6-G9 above F1-F4, brightness above F8, media keys
    -- above the numpad, G1-G5 in a column left of the main block.
    local cells = {
      [210] = { col = -1.25, row = -1.5 },
      [185] = { col = 2.0, row = -1.5 }, [186] = { col = 3.0, row = -1.5 },
      [187] = { col = 4.0, row = -1.5 }, [188] = { col = 5.0, row = -1.5 },
      [153] = { col = 9.5, row = -1.5 },
      [158] = { col = 19.5, row = 0.0 }, [155] = { col = 20.5, row = 0.0 },
      [157] = { col = 21.5, row = 0.0 }, [156] = { col = 22.5, row = 0.0 },
    }
    local controls = { [158] = 0x00e4, [155] = 0x00e5, [157] = 0x00e6, [156] = 0x00e7 }
    for n = 1, 9 do
      controls[179 + n] = 0x018e + n
      if n <= 5 then cells[179 + n] = { col = -1.25, row = n + 0.5 } end
    end
    return { extra_key_cells = cells, vendor_key_controls = controls }
  elseif pid == 0x0a78 then
    return {
      zone_names = { [0] = "Left Secondary", [1] = "Right Secondary", [2] = "Left Primary", [3] = "Right Primary" },
      bass_label = "Subwoofer Volume",
      brightness_levels = { 0, 25, 50, 100 },
      eq_presets = TEN_BAND_PRESETS }
  end
  return {}
end

local USAGE_ORDER_KEYS = {
  "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m",
  "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z",
  "digit1", "digit2", "digit3", "digit4", "digit5", "digit6", "digit7", "digit8",
  "digit9", "digit0", "enter", "escape", "backspace", "tab", "space", "minus",
  "equals", "left_bracket", "right_bracket", "backslash", false, "semicolon",
  "quote", "backtick", "comma", "period", "slash", "caps_lock",
  "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12",
  "print_screen", "scroll_lock", "pause", "insert", "home", "page_up", "delete",
  "end", "page_down", "right", "left", "down", "up",
  "num_lock", "num_div", "num_mul", "num_sub", "num_add", "num_enter",
  "num1", "num2", "num3", "num4", "num5", "num6", "num7", "num8", "num9",
  "num0", "num_dot", "iso_extra", "menu",
}
local MODIFIER_KEYS = {
  [104] = "left_ctrl", [105] = "left_shift", [106] = "left_alt", [107] = "left_super",
  [108] = "right_ctrl", [109] = "right_shift", [110] = "right_alt", [111] = "right_super",
}
local ISO_HASH_LED, LAST_USAGE_LED = 47, 111
local FIRST_NUMPAD_LED, LAST_NUMPAD_LED = 80, 96

local function usage_key(led_id)
  return USAGE_ORDER_KEYS[led_id] or MODIFIER_KEYS[led_id] or nil
end

local function discovered_variant(led_ids, iso, full_size, extra_cells, vendor_controls)
  local keys, next_extra_col = {}, 0
  for _, id in ipairs(led_ids) do
    local key = usage_key(id)
    if iso and id == ISO_HASH_LED then key = "backslash"
    elseif iso and key == "backslash" then key = nil
    elseif not iso and key == "iso_extra" then key = nil
    elseif not full_size and id >= FIRST_NUMPAD_LED and id <= LAST_NUMPAD_LED then key = nil end
    if key then
      keys[#keys + 1] = { led_id = id, key = key }
    elseif id > LAST_USAGE_LED then
      local cell = extra_cells[id]
      if not cell then
        cell = { col = next_extra_col, row = -1.5 }
        next_extra_col = next_extra_col + 1
      end
      keys[#keys + 1] = { led_id = id, cell = cell, vendor_cid = vendor_controls[id] }
    end
  end
  local base = full_size and "full_size" or "tkl"
  return { base = iso and (base .. "_iso") or base, keys = keys }
end

local function discovered_keyboard(led_ids, profile)
  profile = profile or {}
  local present, full_size = {}, false
  for _, id in ipairs(led_ids) do
    present[id] = true
    if id >= FIRST_NUMPAD_LED and id <= LAST_NUMPAD_LED then full_size = true end
  end
  for id = 1, 26 do if not present[id] then return nil end end
  local extra_cells = profile.extra_key_cells or {}
  local vendor_controls = profile.vendor_key_controls or {}
  return {
    ansi = discovered_variant(led_ids, false, full_size, extra_cells, vendor_controls),
    iso = discovered_variant(led_ids, true, full_size, extra_cells, vendor_controls),
    detected_language = "unknown",
    languages = { "u_s", "c_h", "i_t", "d_e", "f_r", "u_k" },
  }, full_size and "full_size" or "t_k_l"
end

local function bind_gkeys_to_function_row(keyboard, gkey_count)
  for _, variant in pairs({ keyboard.ansi, keyboard.iso }) do
    for _, mapping in ipairs(variant.keys) do
      local n = mapping.key and tonumber(mapping.key:match("^f(%d+)$"))
      if n and n <= gkey_count then mapping.remap_cid = n end
    end
  end
end

local CONTROL_KEYS = halod.require("lib.hidpp2.control_keys")

-- Standard keys carry their own control id on FULL_KEY_CUSTOMIZATION devices;
-- a vendor key is bound through the control id its model profile names. The
-- ISO variant binds its two extra keys over the ANSI ids.
local function bind_keys_to_controls(keyboard, buttons)
  local present = {}
  for _, button in ipairs(buttons) do present[button.cid] = true end
  for name, variant in pairs({ ansi = keyboard.ansi, iso = keyboard.iso }) do
    local cid_of_key = {}
    for _, button in ipairs(buttons) do
      local key = CONTROL_KEYS.keys[button.cid]
      if key then cid_of_key[key] = button.cid end
    end
    if name == "iso" then
      for cid, key in pairs(CONTROL_KEYS.iso) do
        if present[cid] then cid_of_key[key] = cid end
      end
    end
    for _, mapping in ipairs(variant.keys) do
      if mapping.key and cid_of_key[mapping.key] then mapping.remap_cid = cid_of_key[mapping.key]
      elseif mapping.vendor_cid and present[mapping.vendor_cid] then mapping.remap_cid = mapping.vendor_cid end
      mapping.vendor_cid = nil
    end
  end
end

local function keyboard_with_remap(keyboard, remap_backend, buttons)
  if keyboard and remap_backend == "gkey" then
    bind_gkeys_to_function_row(keyboard, #buttons)
  elseif keyboard and remap_backend == "fkc" then
    bind_keys_to_controls(keyboard, buttons)
  end
  return keyboard
end

return {
  device_profile = device_profile,
  eq_presets = eq_presets,
  onboard_defaults = onboard_defaults,
  spy_button = spy_button,
  bind_gkeys_to_function_row = bind_gkeys_to_function_row,
  keyboard_with_remap = keyboard_with_remap,
  discovered_keyboard = discovered_keyboard,
}
end
