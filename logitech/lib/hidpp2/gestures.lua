-- SPDX-License-Identifier: GPL-2.0-or-later

return function(api)
local bytes, feature, confirm, sender = api.bytes, api.feature, api.confirm, api.sender
local WHEEL = api.synthetic.wheel

local GESTURES = 0x6501
local THUMBWHEEL = 0x2150
local THUMBWHEEL_GESTURE = 46
local END_OF_TABLE = 0x01
local MAX_FIELDS = 1024
local STEP_REPORT = 0x23

local function find_thumbwheel(dev)
  local divertable = 0
  for start = 0, MAX_FIELDS - 1, 8 do
    local page = feature(dev, GESTURES, 0x00, bytes(start >> 8, start & 0xff, 0))
    for field = 0, 7 do
      local high, low = page:byte(1 + 2 * field) or END_OF_TABLE, page:byte(2 + 2 * field) or 0
      if high == END_OF_TABLE then return nil end
      if (high & 0x80) ~= 0 then
        local can_divert = (high & 0x02) ~= 0
        if low == THUMBWHEEL_GESTURE then return can_divert and divertable or nil end
        if can_divert then divertable = divertable + 1 end
      end
    end
  end
end

local function read_diverted(dev)
  local state = dev.gesture_wheel
  local reply = feature(dev, GESTURES, 0x30, bytes(state.offset, 0x01, state.mask))
  state.diverted = ((reply:byte(1) or 0) & state.mask) ~= 0
end

local function write_diverted(dev, value)
  local state = dev.gesture_wheel
  feature(dev, GESTURES, 0x40, bytes(state.offset, 0x01, state.mask, value and state.mask or 0))
end

local gesture_wheel = {
  probe = function(dev, declare, handle)
    local features = dev.hidpp.features
    if not features[GESTURES] or features[THUMBWHEEL] then return end
    local index = find_thumbwheel(dev)
    if not index then return end
    dev.gesture_wheel = { offset = index >> 3, mask = 1 << (index & 7) }
    read_diverted(dev)
    declare("booleans", { key = "thumbwheel_diversion", label = "Thumb Wheel Diversion", category = "Thumb Wheel" })
    handle("thumbwheel_diversion", function(d, value)
      write_diverted(d, value)
      read_diverted(d)
      confirm("thumb wheel diversion", value, nil, d.gesture_wheel.diverted)
    end)
  end,
  booleans = function(dev, out)
    if dev.gesture_wheel then out[#out + 1] = { key = "thumbwheel_diversion", value = dev.gesture_wheel.diverted } end
  end,
  buttons = function(dev, out)
    if not dev.gesture_wheel then return end
    out[#out + 1] = { cid = WHEEL.left, label = "Thumb Wheel Left", divertable = true, group = 0 }
    out[#out + 1] = { cid = WHEEL.right, label = "Thumb Wheel Right", divertable = true, group = 0 }
  end,
  input = function(dev, report)
    local state = dev.gesture_wheel
    if not state or not state.diverted or sender(dev, report) ~= dev.hidpp.devnum then return nil end
    if report:byte(3) ~= dev.hidpp.features[GESTURES] or report:byte(4) ~= 0x00 then return nil end
    if report:byte(5) ~= STEP_REPORT or report:byte(7) ~= 0x03 then return nil end
    local step = report:byte(8) or 0
    if step >= 0x80 then step = step - 0x100 end
    if step == 0 then return nil end
    local clicked = {}
    for _ = 1, math.abs(step) do clicked[#clicked + 1] = step > 0 and WHEEL.right or WHEEL.left end
    return { pressed = {}, released = {}, clicked = clicked }
  end,
  close = function(dev)
    if dev.gesture_wheel and dev.gesture_wheel.diverted then write_diverted(dev, false) end
  end,
}

return { settings = { gesture_wheel } }
end
