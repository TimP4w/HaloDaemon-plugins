-- SPDX-License-Identifier: GPL-2.0-or-later
-- SPDX-FileCopyrightText: 2012-2013 Daniel Pavel
-- SPDX-FileCopyrightText: 2014-2024 Solaar Contributors <https://pwr-solaar.github.io/Solaar/>

return function(api)
local bytes, feature, unknown_value = api.bytes, api.feature, api.unknown_value

local SOLAR_DASHBOARD = 0x4301
local LED_COLOURS = { { id = "off", label = "Off" }, { id = "red", label = "Red" },
  { id = "orange", label = "Orange" }, { id = "green", label = "Green" } }
local CHARGING_LUX = 200
local MAX_LUX = 0xffff

local function request_report(dev)
  feature(dev, SOLAR_DASHBOARD, 0x00, bytes(1, 1, 0))
end

local solar = {
  probe = function(dev, declare, handle)
    if not dev.hidpp.features[SOLAR_DASHBOARD] then return end
    dev.solar = {}
    request_report(dev)
    declare("ranges", { key = "solar_light_level", label = "Light Level (lux)", min = 0, max = MAX_LUX, step = 1,
      read_only = true, category = "Solar" })
    declare("choices", { key = "solar_led", label = "Status LED", options = LED_COLOURS, default = 0,
      category = "Solar" })
    handle("solar_led", function(d, selected)
      if not LED_COLOURS[selected + 1] then error("LED colour out of range", 0) end
      feature(d, SOLAR_DASHBOARD, 0x10, bytes(selected, 0, 0))
      d.solar.led = selected
    end)
    declare("actions", { key = "solar_measure", label = "Measure Light", category = "Solar" })
    handle("solar_measure", request_report)
  end,
  status = function(dev, status)
    local state = dev.solar
    if not state then return end
    if state.lux then status.ranges.solar_light_level = state.lux end
    if state.led then status.choices.solar_led = state.led end
  end,
  broadcasts = {
    [SOLAR_DASHBOARD] = {
      announced = function(report) return (report:byte(4) >> 4) <= 2 end,
      reread = function(dev, report)
        local state = dev.solar
        if not state then return false end
        local level = report:byte(5) or 0
        if level > 100 then unknown_value(dev, "solar battery level", level) else state.battery = level end
        state.lux = ((report:byte(6) or 0) << 8) | (report:byte(7) or 0)
        return true
      end,
    },
  },
}

local function battery(dev)
  local state = dev.solar
  if not state or not state.battery then return nil end
  return state.battery, (state.lux or 0) > CHARGING_LUX and "charging" or "discharging"
end

return { settings = { solar }, battery = battery }
end
