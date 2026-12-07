-- SPDX-License-Identifier: GPL-2.0-or-later

return function(api)
local bytes, feature, confirm, unknown_value = api.bytes, api.feature, api.confirm, api.unknown_value

local ILLUMINATION = 0x1990

local function be16(reply, i) return ((reply:byte(i) or 0) << 8) | (reply:byte(i + 1) or 0) end

local CONTROLS = {
  { key = "light_brightness", label = "Brightness", info = 0x20, get = 0x30, set = 0x40 },
  { key = "light_temperature", label = "Colour Temperature", info = 0x70, get = 0x80, set = 0x90 },
}

local function read_light(dev)
  local state = dev.illumination
  state.on = ((feature(dev, ILLUMINATION, 0x00):byte(1) or 0) & 0x01) ~= 0
  for _, control in ipairs(state.controls) do control.value = be16(feature(dev, ILLUMINATION, control.get), 1) end
end

local function clamp(control, value) return math.max(control.min, math.min(control.max, value)) end

local function on_grid(control, value)
  local steps = math.floor((clamp(control, value) - control.min) / control.step + 0.5)
  return clamp(control, control.min + steps * control.step)
end

local illumination = {
  probe = function(dev, declare, handle)
    if not dev.hidpp.features[ILLUMINATION] then return end
    local state = { controls = {} }
    for _, control in ipairs(CONTROLS) do
      local info = feature(dev, ILLUMINATION, control.info)
      local min, max = be16(info, 2), be16(info, 4)
      if max > min then
        state.controls[#state.controls + 1] = { key = control.key, label = control.label, get = control.get,
          set = control.set, min = min, max = max, step = math.max(1, be16(info, 6)) }
      elseif max ~= 0 or min ~= 0 then
        unknown_value(dev, control.key .. " range", min)
      end
    end
    dev.illumination = state
    read_light(dev)
    declare("booleans", { key = "light", label = "Light", category = "Light" })
    handle("light", function(d, value)
      feature(d, ILLUMINATION, 0x10, bytes(value and 1 or 0, 0, 0))
      read_light(d)
      confirm("light state", value, nil, d.illumination.on)
    end)
    for _, control in ipairs(state.controls) do
      local value = clamp(control, control.value)
      declare("ranges", { key = control.key, label = control.label, min = control.min, max = control.max,
        step = control.step, default = value, category = "Light" }, value)
      handle(control.key, function(d, requested)
        local target, before = on_grid(control, math.floor(requested + 0.5)), control.value
        feature(d, ILLUMINATION, control.set, bytes(target >> 8, target & 0xff, 0))
        read_light(d)
        confirm(string.lower(control.label), target, before, control.value)
      end)
    end
  end,
  booleans = function(dev, out)
    if dev.illumination then out[#out + 1] = { key = "light", value = dev.illumination.on } end
  end,
  status = function(dev, status)
    for _, control in ipairs(dev.illumination and dev.illumination.controls or {}) do
      status.ranges[control.key] = clamp(control, control.value)
    end
  end,
  broadcasts = {
    [ILLUMINATION] = {
      announced = function(report) return (report:byte(4) >> 4) <= 2 end,
      reread = function(dev)
        if not dev.illumination then return false end
        read_light(dev)
        return true
      end,
    },
  },
}

return { settings = { illumination } }
end
