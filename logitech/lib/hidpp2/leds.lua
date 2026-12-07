-- SPDX-License-Identifier: GPL-2.0-or-later

return function(api)
local bytes, feature, known, confirm = api.bytes, api.feature, api.known, api.confirm

local LED_CONTROL = 0x1300
local STATES = { { id = "off", label = "Off", wire = 0x0001 }, { id = "on", label = "On", wire = 0x0002 } }
local KINDS = { [1] = "Battery LED", [2] = "DPI LED", [3] = "Profile LED", [4] = "Logo LED", [5] = "Status LED" }

local function led_key(index) return "led_" .. index end

local function read_software(dev)
  dev.leds.software = (feature(dev, LED_CONTROL, 0x20):byte(1) or 0) ~= 0
end

local function set_software(dev, value)
  feature(dev, LED_CONTROL, 0x30, bytes(value and 1 or 0, 0, 0))
  read_software(dev)
  confirm("LED software control", value, nil, dev.leds.software)
  dev.leds.claimed = value or nil
  if not value then
    for _, led in ipairs(dev.leds.list) do led.state = nil end
  end
end

local leds = {
  probe = function(dev, declare, handle)
    if not dev.hidpp.features[LED_CONTROL] then return end
    local count = feature(dev, LED_CONTROL, 0x00):byte(1) or 0
    local list = {}
    for index = 0, count - 1 do
      local info = feature(dev, LED_CONTROL, 0x10, bytes(index, 0, 0))
      local caps = ((info:byte(4) or 0) << 8) | (info:byte(5) or 0)
      local options = {}
      for _, state in ipairs(STATES) do
        if (caps & state.wire) ~= 0 then options[#options + 1] = state end
      end
      if #options > 0 then
        list[#list + 1] = { index = info:byte(1) or index, options = options,
          name = known(dev, "LED kind", KINDS, info:byte(2) or 0, "LED " .. (index + 1)) }
      end
    end
    if #list == 0 then return end
    dev.leds = { list = list }
    read_software(dev)
    declare("booleans", { key = "led_software_control", label = "Software LED Control", category = "Status LEDs" })
    handle("led_software_control", set_software)
    for _, led in ipairs(list) do
      local options = {}
      for i, state in ipairs(led.options) do options[i] = { id = state.id, label = state.label } end
      declare("choices", { key = led_key(led.index), label = led.name, options = options, default = 0,
        category = "Status LEDs" })
      handle(led_key(led.index), function(d, selected)
        if not d.leds.software then error("turn on software LED control first", 0) end
        local state = led.options[selected + 1] or error("LED state out of range", 0)
        feature(d, LED_CONTROL, 0x50, bytes(led.index, state.wire >> 8, state.wire & 0xff))
        led.state = selected
      end)
    end
  end,
  booleans = function(dev, out)
    if dev.leds then out[#out + 1] = { key = "led_software_control", value = dev.leds.software } end
  end,
  status = function(dev, status)
    for _, led in ipairs(dev.leds and dev.leds.list or {}) do
      if led.state then status.choices[led_key(led.index)] = led.state end
    end
  end,
  close = function(dev)
    if dev.leds and dev.leds.claimed then feature(dev, LED_CONTROL, 0x30, bytes(0, 0, 0)) end
  end,
}

return { settings = { leds } }
end
