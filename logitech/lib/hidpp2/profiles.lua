-- SPDX-License-Identifier: GPL-2.0-or-later
-- Onboard-profile defaults, EQ presets and keyboard layouts derived from device data.

return function()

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

local SPECIAL_NAMES = { [0x01] = "Wheel Left", [0x02] = "Wheel Right", [0x03] = "DPI Up", [0x04] = "DPI Down",
  [0x07] = "DPI Shift", [0x0a] = "Profile Cycle" }

local function spy_label(p, button)
  local binding = p and p.buttons[button]
  return binding and binding.kind == "special" and SPECIAL_NAMES[binding.code] or nil
end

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

local function discovered_variant(led_ids, iso, full_size)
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
      keys[#keys + 1] = { led_id = id, cell = { col = next_extra_col, row = -1.5 } }
      next_extra_col = next_extra_col + 1
    end
  end
  local base = full_size and "full_size" or "tkl"
  return { base = iso and (base .. "_iso") or base, keys = keys }
end

local function discovered_keyboard(led_ids)
  local present, full_size = {}, false
  for _, id in ipairs(led_ids) do
    present[id] = true
    if id >= FIRST_NUMPAD_LED and id <= LAST_NUMPAD_LED then full_size = true end
  end
  for id = 1, 26 do if not present[id] then return nil end end
  return {
    ansi = discovered_variant(led_ids, false, full_size),
    iso = discovered_variant(led_ids, true, full_size),
    detected_language = "unknown",
    languages = { "u_s", "c_h", "i_t", "d_e", "f_r", "u_k" },
  }, full_size and "full_size" or "t_k_l"
end

local CONTROL_KEYS = halod.require("lib.hidpp2.control_keys")

-- A keyboard whose G-keys have no LEDs of their own runs them on the F-row.
local function gkey_cid(mapping, gkey_count, gkeys_lit)
  local n = CONTROL_KEYS.gkey_led(mapping.led_id)
  if gkeys_lit then return n and n <= gkey_count and n or nil end
  n = mapping.key and tonumber(mapping.key:match("^f(%d+)$"))
  return n and n <= gkey_count and n or nil
end

local function bind_gkeys(keyboard, gkey_count)
  local lit = false
  for _, mapping in ipairs(keyboard.ansi.keys) do
    if CONTROL_KEYS.gkey_led(mapping.led_id) then lit = true end
  end
  for _, variant in pairs({ keyboard.ansi, keyboard.iso }) do
    for _, mapping in ipairs(variant.keys) do mapping.remap_cid = gkey_cid(mapping, gkey_count, lit) end
  end
end

-- Standard keys and the vendor keys of the per-key LED space carry their own
-- control id on REPROG_CONTROLS and FULL_KEY_CUSTOMIZATION keyboards. The ISO
-- variant binds its two extra keys over the ANSI ids.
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
      local vendor = CONTROL_KEYS.vendor_leds[mapping.led_id]
      if mapping.key and cid_of_key[mapping.key] then mapping.remap_cid = cid_of_key[mapping.key]
      elseif vendor and present[vendor] then mapping.remap_cid = vendor end
    end
  end
end

local function keyboard_with_remap(keyboard, remap_backend, buttons)
  if keyboard and remap_backend == "gkey" then
    bind_gkeys(keyboard, #buttons)
  elseif keyboard and (remap_backend == "fkc" or remap_backend == "reprog") then
    bind_keys_to_controls(keyboard, buttons)
  end
  return keyboard
end

return {
  eq_presets = eq_presets,
  onboard_defaults = onboard_defaults,
  spy_button = spy_button,
  spy_label = spy_label,
  keyboard_with_remap = keyboard_with_remap,
  discovered_keyboard = discovered_keyboard,
}
end
