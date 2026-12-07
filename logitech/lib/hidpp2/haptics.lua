-- SPDX-License-Identifier: GPL-2.0-or-later

return function(api)
local bytes, feature, unknown_value, confirm = api.bytes, api.feature, api.unknown_value, api.confirm

local HAPTIC_FEEDBACK = 0x19b0
local FORCE_BUTTON = 0x19c0
local HAPTICS_ENABLED = 0x01
local CHANGEABLE = 0x0001

local function has(dev, code) return dev.hidpp.features[code] ~= nil end

local function be16(reply, i) return ((reply:byte(i) or 0) << 8) | (reply:byte(i + 1) or 0) end

local function decode_haptics(dev, reply)
  local intensity = reply:byte(2) or 0
  if intensity > 100 then unknown_value(dev, "haptic intensity", intensity) end
  dev.haptics = { flags = reply:byte(1) or 0, intensity = math.min(intensity, 100) }
end

local function write_haptics(dev, flags, intensity)
  decode_haptics(dev, feature(dev, HAPTIC_FEEDBACK, 0x20, bytes(flags, intensity, 0)))
end

local haptics = {
  probe = function(dev, declare, handle)
    if not has(dev, HAPTIC_FEEDBACK) then return end
    decode_haptics(dev, feature(dev, HAPTIC_FEEDBACK, 0x10))
    declare("booleans", { key = "haptics", label = "Haptic Feedback", category = "Haptics" })
    handle("haptics", function(d, value)
      local state = d.haptics
      write_haptics(d, value and (state.flags | HAPTICS_ENABLED) or (state.flags & ~HAPTICS_ENABLED), state.intensity)
      confirm("haptic feedback state", value, nil, (d.haptics.flags & HAPTICS_ENABLED) ~= 0)
    end)
    declare("ranges", { key = "haptic_intensity", label = "Haptic Intensity", min = 0, max = 100, step = 1,
      default = dev.haptics.intensity, category = "Haptics" }, dev.haptics.intensity)
    handle("haptic_intensity", function(d, value)
      local before = d.haptics.intensity
      local intensity = math.max(0, math.min(100, math.floor(value + 0.5)))
      write_haptics(d, d.haptics.flags, intensity)
      confirm("haptic intensity", intensity, before, d.haptics.intensity)
    end)
  end,
  booleans = function(dev, out)
    if dev.haptics then out[#out + 1] = { key = "haptics", value = (dev.haptics.flags & HAPTICS_ENABLED) ~= 0 } end
  end,
  status = function(dev, status)
    if dev.haptics then status.ranges.haptic_intensity = dev.haptics.intensity end
  end,
}

local function force_key(index) return "force_threshold_" .. index end

local function read_threshold(dev, button)
  button.threshold = be16(feature(dev, FORCE_BUTTON, 0x20, bytes(button.index)), 1)
end

local force_buttons = {
  probe = function(dev, declare, handle)
    if not has(dev, FORCE_BUTTON) then return end
    local count = feature(dev, FORCE_BUTTON, 0x00):byte(1) or 0
    local buttons = {}
    for index = 0, count - 1 do
      local info = feature(dev, FORCE_BUTTON, 0x10, bytes(index))
      local button = { index = index, changeable = (be16(info, 1) & CHANGEABLE) ~= 0,
        default = be16(info, 3), max = be16(info, 5), min = be16(info, 7) }
      if button.min <= button.default and button.default <= button.max then
        read_threshold(dev, button)
        buttons[#buttons + 1] = button
      else
        unknown_value(dev, "force button range", index)
      end
    end
    if #buttons == 0 then return end
    dev.force_buttons = buttons
    for _, button in ipairs(buttons) do
      local value = math.max(button.min, math.min(button.max, button.threshold))
      declare("ranges", { key = force_key(button.index),
        label = #buttons > 1 and ("Force Button " .. (button.index + 1) .. " Threshold") or "Force Button Threshold",
        min = button.min, max = button.max, step = 1, default = value, read_only = not button.changeable,
        category = "Force Button" }, value)
      if button.changeable then
        handle(force_key(button.index), function(d, requested)
          local threshold = math.max(button.min, math.min(button.max, math.floor(requested + 0.5)))
          local before = button.threshold
          feature(d, FORCE_BUTTON, 0x30, bytes(button.index, threshold >> 8, threshold & 0xff))
          read_threshold(d, button)
          confirm("force button threshold", threshold, before, button.threshold)
        end)
      end
    end
  end,
  status = function(dev, status)
    for _, button in ipairs(dev.force_buttons or {}) do
      status.ranges[force_key(button.index)] = math.max(button.min, math.min(button.max, button.threshold))
    end
  end,
}

return { settings = { haptics, force_buttons } }
end
