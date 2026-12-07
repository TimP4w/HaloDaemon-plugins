-- SPDX-License-Identifier: GPL-2.0-or-later

return function(api)
local bytes, feature, unknown_value, confirm = api.bytes, api.feature, api.unknown_value, api.confirm
local unreachable = api.unreachable

local VERTICAL_SCROLLING = 0x2100
local MOUSE_POINTER = 0x2200
local EXTENDED_DPI = 0x2202
local POINTER_SCALING = 0x2205
local MODE_STATUS = 0x8090

local SENSOR = 0
local RANGE_PAGES = 16
local HYPHEN = 0xe000
local Y_AXIS, LIFT_OFF = 0x01, 0x02
local ROLLER_TYPES = { [0x01] = true, [0x03] = true, [0x04] = true, [0x05] = true, [0x06] = true }
local SPEED_MIN, SPEED_MAX, SPEED_ONE = 0x0020, 0x0300, 0x0100

local function has(dev, code) return dev.hidpp.features[code] ~= nil end

local function clamp(value, min, max) return math.max(min, math.min(max, value)) end

local function word(stream, i) return (stream[i] << 8) | stream[i + 1] end

local function terminated_length(stream)
  for i = 1, #stream - 1, 2 do
    if word(stream, i) == 0 then return i - 1 end
  end
end

local function expand_dpi_ranges(stream, length)
  local values, previous, i = {}, nil, 1
  while i < length do
    local value = word(stream, i)
    if value >= HYPHEN then
      local step = value & ~HYPHEN
      if not previous or step == 0 or i + 3 > length then return {} end
      local last = word(stream, i + 2)
      if last >= HYPHEN or last < previous then return {} end
      for dpi = previous + step, last - 1, step do values[#values + 1] = dpi end
      values[#values + 1], previous, i = last, last, i + 4
    else
      values[#values + 1], previous, i = value, value, i + 2
    end
  end
  table.sort(values)
  local out = {}
  for _, value in ipairs(values) do
    if value ~= out[#out] then out[#out + 1] = value end
  end
  return out
end

local function dpi_ranges(dev)
  local stream = {}
  for page = 0, RANGE_PAGES - 1 do
    local reply = feature(dev, EXTENDED_DPI, 0x20, bytes(SENSOR, 0, page))
    if reply:byte(1) ~= SENSOR or reply:byte(2) ~= 0 or reply:byte(3) ~= page then
      error("DPI range page answers another request")
    end
    for i = 4, 16 do stream[#stream + 1] = reply:byte(i) or 0 end
    local length = terminated_length(stream)
    if length then return expand_dpi_ranges(stream, length) end
  end
  error("DPI range list has no end")
end

local function dpi_parameters(dev)
  local reply = feature(dev, EXTENDED_DPI, 0x50, bytes(SENSOR))
  if reply:byte(1) ~= SENSOR then error("DPI parameters answer another sensor") end
  local lod = reply:byte(10) or 0
  if lod > 3 then unknown_value(dev, "lift-off distance", lod) end
  return { x = ((reply:byte(2) or 0) << 8) | (reply:byte(3) or 0), lod = lod }
end

local extended_dpi = {
  read = function(dev)
    if not has(dev, EXTENDED_DPI) then return nil end
    if (feature(dev, EXTENDED_DPI, 0x00):byte(1) or 0) == 0 then return nil end
    local caps = feature(dev, EXTENDED_DPI, 0x10, bytes(SENSOR))
    if caps:byte(1) ~= SENSOR then error("DPI capabilities answer another sensor") end
    local available = dpi_ranges(dev)
    dev.extended_dpi = { caps = caps:byte(3) or 0 }
    return available, dpi_parameters(dev).x
  end,
  set = function(dev, dpi)
    local state = assert(dev.extended_dpi, "EXTENDED_DPI unavailable")
    local current = dpi_parameters(dev)
    local y = (state.caps & Y_AXIS) ~= 0 and dpi or 0
    local lod = (state.caps & LIFT_OFF) ~= 0 and current.lod or 0
    local function write()
      local echo = feature(dev, EXTENDED_DPI, 0x60, bytes(SENSOR, dpi >> 8, dpi & 0xff, y >> 8, y & 0xff, lod))
      if echo:byte(1) ~= SENSOR then error("DPI write answers another sensor") end
    end
    write()
    if dpi_parameters(dev).x ~= dpi then
      write()
      local after = dpi_parameters(dev).x
      if after ~= dpi then error(string.format("the sensor kept %d DPI", after), 0) end
    end
    dev.current_dpi = dpi
  end,
}

local dpi_broadcast = {
  broadcasts = {
    [EXTENDED_DPI] = {
      announced = function(report) return (report:byte(4) >> 4) == 0 end,
      reread = function(dev)
        if not dev.extended_dpi then return false end
        dev.current_dpi = dpi_parameters(dev).x
        return true
      end,
    },
  },
}

local function read_only_range(declare, key, label, max, value, category)
  declare("ranges", { key = key, label = label, min = 0, max = max, step = 1, default = value,
    read_only = true, category = category }, value)
end

local scrolling = {
  probe = function(dev, declare)
    if not has(dev, VERTICAL_SCROLLING) then return end
    local reply = feature(dev, VERTICAL_SCROLLING, 0x00)
    local roller = reply:byte(1) or 0
    if not ROLLER_TYPES[roller] then unknown_value(dev, "roller type", roller) end
    read_only_range(declare, "wheel_ratchets", "Wheel Ratchets per Turn", 255, reply:byte(2) or 0, "Scroll Wheel")
    read_only_range(declare, "wheel_lines", "Lines per Notch", 255, reply:byte(3) or 0, "Scroll Wheel")
  end,
}

local mouse_pointer = {
  probe = function(dev, declare)
    if not has(dev, MOUSE_POINTER) then return end
    local reply = feature(dev, MOUSE_POINTER, 0x00)
    local resolution = ((reply:byte(1) or 0) << 8) | (reply:byte(2) or 0)
    read_only_range(declare, "sensor_resolution", "Sensor Resolution", 0xffff, resolution, "Pointer")
    read_only_range(declare, "pointer_acceleration", "Pointer Acceleration", 3, (reply:byte(3) or 0) & 0x03, "Pointer")
  end,
}

local function speed_percent(raw)
  return clamp(math.floor(raw * 100 / SPEED_ONE + 0.5), 13, 300)
end

local function read_scaling(dev)
  local reply = feature(dev, POINTER_SCALING, 0x00)
  local raw = ((reply:byte(1) or 0) << 8) | (reply:byte(2) or 0)
  if raw == 0 then unknown_value(dev, "pointer scaling", raw) end
  return raw
end

local pointer_speed = {
  probe = function(dev, declare, handle)
    if not has(dev, POINTER_SCALING) then return end
    dev.pointer_scaling = read_scaling(dev)
    local percent = speed_percent(dev.pointer_scaling)
    declare("ranges", { key = "pointer_speed", label = "Pointer Speed (%)", min = 13, max = 300, step = 1,
      default = percent, category = "Pointer" }, percent)
    handle("pointer_speed", function(d, value)
      local raw = clamp(math.floor(value * SPEED_ONE / 100 + 0.5), SPEED_MIN, SPEED_MAX)
      local before = d.pointer_scaling
      feature(d, POINTER_SCALING, 0x10, bytes(raw >> 8, raw & 0xff, 0))
      d.pointer_scaling = read_scaling(d)
      confirm("pointer speed", raw, before, d.pointer_scaling)
    end)
  end,
  status = function(dev, status)
    if dev.pointer_scaling then status.ranges.pointer_speed = speed_percent(dev.pointer_scaling) end
  end,
}

local function read_mode_status(dev)
  dev.mode_status.performance = ((feature(dev, MODE_STATUS, 0x00):byte(1) or 0) & 0x01) ~= 0
end

local mode_status = {
  probe = function(dev, declare, handle)
    if not has(dev, MODE_STATUS) then return end
    local ok, config = pcall(feature, dev, MODE_STATUS, 0x20)
    if not ok and unreachable(config) then error(config, 0) end
    local settable = ok and ((config:byte(2) or 0) & 0x02) ~= 0
    dev.mode_status = {}
    read_mode_status(dev)
    declare("booleans", { key = "performance_mode", label = "Performance Mode", category = "Performance",
      read_only = not settable })
    if settable then
      handle("performance_mode", function(d, value)
        feature(d, MODE_STATUS, 0x10, bytes(value and 0x01 or 0x00, 0, 0x01, 0))
        read_mode_status(d)
        confirm("performance mode", value, nil, d.mode_status.performance)
      end)
    end
  end,
  booleans = function(dev, out)
    if not dev.mode_status then return end
    pcall(read_mode_status, dev)
    out[#out + 1] = { key = "performance_mode", value = dev.mode_status.performance }
  end,
}

return {
  extended_dpi = extended_dpi,
  settings = { dpi_broadcast, scrolling, mouse_pointer, pointer_speed, mode_status },
}
end
