-- SPDX-License-Identifier: GPL-2.0-or-later
-- SPDX-FileCopyrightText: 2012-2013 Daniel Pavel
-- SPDX-FileCopyrightText: 2014-2024 Solaar Contributors <https://pwr-solaar.github.io/Solaar/>
--
-- Logitech HID++ 2.0.  The framing and feature enumeration below are derived
-- from Solaar's HID++ implementation.  Keep this protocol layer in one place:
-- device feature callbacks must only call `feature()` and never assemble an
-- ad-hoc report.

return function(hidpp1_factory)

local SHORT, LONG = 0x10, 0x11
local DIRECT = 0xff
-- Not 0x01: the kernel's hid-logitech-hidpp uses it, and ROOT replies carry
-- nothing else to tell its lookups from ours.
local SW_ID = 0x0a

local FEATURE_SET = 0x0001
local DEVICE_INFORMATION = 0x0003
local DEVICE_NAME = 0x0005
local DEVICE_FRIENDLY_NAME = 0x0007

local BATTERY_VOLTAGE = 0x1001
local UNIFIED_BATTERY = 0x1004
local ADC_MEASUREMENT = 0x1f20
local WIRELESS_DEVICE_STATUS = 0x1d4b
local ADJUSTABLE_DPI = 0x2201
local REPORT_RATE = 0x8060
local EXT_REPORT_RATE = 0x8061
local RGB_EFFECTS = 0x8071
local COLOR_LED_EFFECTS = 0x8070
local PER_KEY_LIGHTING_V2 = 0x8081
local ONBOARD_PROFILES = 0x8100
local PROFILE_MANAGEMENT = 0x8101
local KEYBOARD_LAYOUT_2 = 0x4540
local REPROG_CONTROLS_V4 = 0x1b04
local FULL_KEY_CUSTOMIZATION = 0x1b05
local CONTROL_LIST = 0x1b10
local GKEY = 0x8010
local MOUSE_BUTTON_SPY = 0x8110
local SIDETONE = 0x8300
local EQUALIZER = 0x8310
local BASS_TONE = 0x8305
local HIRES_WHEEL = 0x2121
local BRIGHTNESS_CONTROL = 0x8040
local BATTERY_STATUS = 0x1000
local EXTENDED_DPI = 0x2202
local PERSISTENT_REMAP = 0x1c00
local SOLAR_DASHBOARD = 0x4301

local SYNTHETIC = {
  wheel = { left = 0xf001, right = 0xf002, tap = 0xf003 },
  gesture = { up = 0xf011, down = 0xf012, left = 0xf013, right = 0xf014, tap = 0xf015 },
}
local function is_synthetic(cid) return cid >= 0xf000 end
local solar

local function bytes(...) return string.char(...) end

local function unknown_value(dev, what, value)
  dev.unknown_values = dev.unknown_values or {}
  local key = what .. "=" .. value
  if dev.unknown_values[key] then return end
  dev.unknown_values[key] = true
  local devnum = dev.hidpp and dev.hidpp.devnum or tonumber(dev.match and dev.match.key) or DIRECT
  log(string.format("logitech: device 0x%02x reported unknown %s 0x%02x", devnum, what, value))
end

local function known(dev, what, names, value, fallback)
  local name = names[value]
  if name ~= nil then return name end
  unknown_value(dev, what, value)
  return fallback
end

local REPORT_SIZES = { [SHORT] = 7, [LONG] = 20 }

local function hidpp_report(report)
  local size = REPORT_SIZES[report:byte(1)]
  return size ~= nil and #report >= size
end

local RECEIVER_TABLE = halod.require("lib.receivers")
local MAX_SLOTS = RECEIVER_TABLE.max_slots

local function slot_number(devnum) return devnum >= 1 and devnum <= MAX_SLOTS end

local function sender(dev, report)
  local devnum = report:byte(2)
  -- Bluetooth devices answer a request sent to 0xff with device number 0x00.
  if devnum == 0x00 and dev.direct_link then return DIRECT end
  return devnum
end

local function packet(devnum, sub_id, address, payload, long)
  local size, report = long and 20 or 7, long and LONG or SHORT
  local out = bytes(report, devnum, sub_id, address) .. (payload or "")
  if #out > size then error("HID++ payload exceeds report size") end
  return out .. string.rep("\0", size - #out)
end

-- Route a built frame to the collection that accepts its report ID: a long
-- (0x11) frame goes to the companion collection when the device exposes one
-- (Windows splits the HID++ interface into a short and a long collection),
-- otherwise to the primary.  Writes must be routed to the matching collection;
-- replies are matched by `dispatch` wherever they land.
local function send(dev, wire)
  if wire:byte(1) == LONG and dev.transport:has_companion() then
    dev.transport:write_companion(wire)
  else
    dev.transport:write(wire)
  end
end

-- Read replies until the one answering `(devnum, sub)` arrives, mirroring the
-- native messenger's dispatch. Both bounds are needed: a receiver relays every
-- paired device's traffic onto this handle, so an active sibling exhausts a
-- report count while a waking device outlasts a short run of empty windows.
local DISPATCH_BUDGET_MS = 1000
local MAX_EMPTY_WINDOWS = 4
-- Flash writes and profile reloads keep a keyboard silent for well over the
-- normal empty-window allowance; profile-management calls wait these out.
local PATIENT_BUDGET_MS = 4000
local PATIENT_EMPTY_WINDOWS = 100
-- A device reached without a receiver can sit behind a Bluetooth link that
-- drops reports, so each request and the whole initialize probe wait longer.
local DIRECT_BUDGET_MS = 5000
local DIRECT_EMPTY_WINDOWS = 20
local PROBE_BUDGET_MS = 25000

-- The two error classes share one code space with different meanings: a 0x8f
-- reply is the receiver's own HID++ 1.0 verdict on the relayed request (the
-- device may be off or unpaired), a 0xff reply is the device's HID++ 2.0
-- feature error. Both carry the failed feature index at byte 4, so only the
-- class tells them apart.
local HIDPP1_ERRORS = {
  [0x01] = "invalid command", [0x02] = "invalid address", [0x03] = "invalid value",
  [0x04] = "connection failed", [0x05] = "too many devices", [0x06] = "already exists",
  [0x07] = "busy", [0x08] = "unknown device", [0x09] = "resource error",
  [0x0a] = "request unavailable", [0x0b] = "invalid parameter", [0x0c] = "wrong PIN",
}
local HIDPP2_ERRORS = {
  [0x01] = "unknown", [0x02] = "invalid argument", [0x03] = "out of range",
  [0x04] = "hardware error", [0x05] = "internal", [0x06] = "invalid feature index",
  [0x07] = "invalid function id", [0x08] = "busy", [0x09] = "unsupported",
}

local function error_response(reply)
  local receiver = reply:byte(3) == 0x8f
  local code = reply:byte(6) or 0
  local names = receiver and HIDPP1_ERRORS or HIDPP2_ERRORS
  error(string.format("HID++ error 0x%02x (%s) from %s, feature index 0x%02x func 0x%02x",
    code, names[code] or "unnamed",
    receiver and "the receiver (HID++ 1.0)" or "the device (HID++ 2.0)",
    reply:byte(4) or 0, (reply:byte(5) or 0) & (receiver and 0xff or 0xf0)))
end

-- Failures are strings because they cross into the daemon; these read back
-- the two messages raised here, so no caller matches error text itself.
local UNANSWERED = "HID++ response did not arrive"
local ASLEEP = "HID++ device asleep (zeroed reply)"
local RELAYED = "HID++ reply came from a receiver slot"

local function unanswered(err)
  return tostring(err):find(UNANSWERED, 1, true) ~= nil
end

local function relayed(err)
  return tostring(err):find(RELAYED, 1, true) ~= nil
end

-- A sleeping slot either answers nothing or lets the receiver answer with a
-- zeroed record in place of the device.
local function unreachable(err)
  local text = tostring(err)
  return text:find(UNANSWERED, 1, true) ~= nil or text:find(ASLEEP, 1, true) ~= nil
end

-- The code of an error reply and whether the receiver raised it; nil for any
-- other failure.
local function hidpp_error(err)
  local code, source = tostring(err):match("HID%+%+ error 0x(%x%x) %(.-%) from the (%a+)")
  if code then return tonumber(code, 16), source == "receiver" end
end

local function retrying(attempts, retryable)
  return function(fn, ...)
    local last_error
    for _ = 1, attempts do
      local ok, value = pcall(fn, ...)
      if ok then return value end
      if not retryable(value) then error(value, 0) end
      last_error = value
    end
    error(last_error, 0)
  end
end

-- Repeats a request the device left unanswered. A late reply to an earlier
-- attempt carries the same devnum, feature index, function and software id,
-- so it satisfies the repeat.
local retry = retrying(3, unreachable)

local MAX_REPORT_BYTES = 64

local function selected(reply, selector)
  if selector == nil then return true end
  if type(selector) == "function" then return selector(reply) end
  return reply:byte(5) == selector
end

local function dispatch(dev, devnum, sub, address, selector, patient)
  local budget = patient and PATIENT_BUDGET_MS or DISPATCH_BUDGET_MS
  local max_empty = patient and PATIENT_EMPTY_WINDOWS or MAX_EMPTY_WINDOWS
  if dev.direct_link and dev.hidpp_answered then
    budget, max_empty = math.max(budget, DIRECT_BUDGET_MS), math.max(max_empty, DIRECT_EMPTY_WINDOWS)
  end
  local deadline = halod.monotonic_ms() + budget
  if dev.probe_deadline then deadline = math.min(deadline, dev.probe_deadline) end
  local empties = 0
  while halod.monotonic_ms() < deadline do
    local reply = dev.transport:read_any(MAX_REPORT_BYTES)
    if #reply == 0 then
      empties = empties + 1
      if empties >= max_empty then break end
    elseif not hidpp_report(reply) then
      dev.transport:defer_event(reply)
    else
      empties = 0
      local rdev, rsub = sender(dev, reply), reply:byte(3)
      local failed = rsub == 0x8f or rsub == 0xff
      local answers = failed and reply:byte(4) == sub and reply:byte(5) == address
        or not failed and rsub == sub and reply:byte(4) == address
      if rdev ~= devnum then
        if answers and dev.direct_link and slot_number(rdev) then error(RELAYED) end
        dev.transport:defer_event(reply)
      elseif failed then
        if answers then
          if rsub == 0xff then dev.hidpp_answered = true end
          error_response(reply)
        end
        dev.transport:defer_event(reply)
      elseif answers and selected(reply, selector) then
        dev.hidpp_answered = true
        return reply:sub(5)
      else
        dev.transport:defer_event(reply)
      end
    end
  end
  error(UNANSWERED)
end

local function request(dev, devnum, feature_index, func, args, patient, accept)
  args = args or ""
  local long = dev.long_only or feature_index ~= 0 or #args > 3
  local address = func | SW_ID
  if not long and not pcall(send, dev, packet(devnum, feature_index, address, args, false)) then
    dev.long_only, long = true, true
  end
  if long then send(dev, packet(devnum, feature_index, address, args, true)) end
  return dispatch(dev, devnum, feature_index, address, accept, patient)
end

local function long_only_collection(match)
  return not match.key and match.usage_page == 0xff43 and match.usage == 0x0202
end

-- HID++ 1.0 receiver register read.  Register 0x2B5 is selected with sub-id
-- 0x83 (the high address bit becomes sub-id bit 1), unlike HID++ 2.0 features.
-- The request is always a short report, but its reply mirrors the payload
-- size: the device-count register answers short, the pairing records answer
-- long — so the reply is matched through `dispatch`, not a fixed collection.
local hidpp1 = hidpp1_factory({
  bytes = bytes, packet = packet, send = send, dispatch = dispatch,
})
local v1_read, v1_write = hidpp1.read, hidpp1.write
local bolt = halod.require("lib.bolt")({
  bytes = bytes, packet = packet, send = send, dispatch = dispatch,
  read = v1_read, write = v1_write, hidpp_error = hidpp_error,
})

local RECEIVERS = {}
for _, family in ipairs(RECEIVER_TABLE.families) do
  for _, pid in ipairs(family.pids) do
    RECEIVERS[pid] = { name = family.name, protocol = family.protocol,
      max_slots = family.slots_by_pid and family.slots_by_pid[pid] or family.slots }
  end
end

local PAIRED_KINDS = { [0] = "other", [1] = "keyboard", [2] = "mouse", [3] = "keyboard", [4] = "other",
  [7] = "other", [8] = "mouse", [9] = "mouse", [0x0a] = "other", [0x0b] = "other", [0x0c] = "other",
  [0x0d] = "headset" }

local function paired_device_type(dev, kind)
  if not kind then return "other" end
  return known(dev, "paired device kind", PAIRED_KINDS, kind & 0x0f, "other")
end

local function feature_index(dev, devnum, code)
  local reply = request(dev, devnum, 0, 0x00, bytes((code >> 8) & 0xff, code & 0xff))
  local index = reply:byte(1) or 0
  return index ~= 0 and index or nil
end

-- ROOT getProtocolVersion is the HID++ liveness ping: it echoes the payload
-- byte and reports the protocol version. Only the live device can produce
-- that reply — the receiver answers with a HID++ 1.0 error for an
-- unreachable slot, and a request bounced back unanswered carries version
-- zero.
local PING_DATA = 0x5a

local function ping(dev, devnum)
  local reply = request(dev, devnum, 0, 0x10, bytes(0, 0, PING_DATA))
  if (reply:byte(1) or 0) == 0 or reply:byte(3) ~= PING_DATA then error(ASLEEP) end
end

local FEATURE_ENTRY_ATTEMPTS = 4
local retry_entry = retrying(FEATURE_ENTRY_ATTEMPTS, unanswered)

local function feature_entry(dev, devnum, fs, entry, features)
  local function answers_entry(reply)
    local code = ((reply:byte(5) or 0) << 8) | (reply:byte(6) or 0)
    return code == 0 or features[code] == nil or features[code] == entry
  end
  return retry_entry(request, dev, devnum, fs, 0x10, bytes(entry), false, answers_entry)
end

local function enumerate_features(dev, devnum)
  local fs = feature_index(dev, devnum, FEATURE_SET)
  -- A receiver answers ROOT for a sleeping slot with a zeroed record, not an
  -- error; accepting it would publish a capability-less device.
  if not fs then error(ASLEEP) end
  local count = request(dev, devnum, fs, 0x00):byte(1) or 0
  local features = { [0] = 0, [FEATURE_SET] = fs }
  local versions = {}
  local discovered = 0
  for i = 1, count do
    local reply = feature_entry(dev, devnum, fs, i, features)
    local high, low = reply:byte(1), reply:byte(2)
    if high and low then
      local code = (high << 8) | low
      if code ~= 0 then
        features[code], versions[code] = i, reply:byte(4) or 0
        discovered = discovered + 1
      end
    end
  end
  -- ROOT can be answered from the receiver's pairing cache while the slot
  -- itself is still unreachable, so the zeroed record moves to the count or
  -- the ids. A device that enumerates nothing is asleep, not featureless.
  if discovered == 0 then error(ASLEEP) end
  return { features = features, versions = versions }
end

local function feature_version_at_least(dev, code, version)
  local versions = dev.hidpp and dev.hidpp.versions
  return versions ~= nil and versions[code] ~= nil and versions[code] >= version
end

local function unit_id(info)
  local a, b, c, d = info:byte(2, 5)
  if not d then return nil end
  local id = string.format("%02X%02X%02X%02X", a, b, c, d)
  return id ~= "00000000" and id ~= "FFFFFFFF" and id or nil
end

-- Feature tables by unit ID. Receiver children share their root's VM, so a
-- child that sleeps and wakes is re-initialized against this cache.
local known_tables = {}

local function cached_walk(dev, devnum)
  if next(known_tables) == nil then return nil end
  local index = feature_index(dev, devnum, DEVICE_INFORMATION)
  if not index then return nil end
  local info = request(dev, devnum, index, 0x00)
  local walk = known_tables[unit_id(info) or ""]
  if not walk or walk.features[DEVICE_INFORMATION] ~= index then return nil end
  dev.device_info = info
  return walk
end

local function discover(dev, devnum)
  dev.device_info = nil
  -- A sleeping receiver slot can get ROOT and parts of the walk answered
  -- from the receiver's cache instead of the device, which would register a
  -- capability-less device that nothing ever re-initializes. Prove the slot
  -- is awake before trusting anything it enumerates; a direct device has no
  -- relay in the path and fails hard on its own.
  if devnum ~= DIRECT then ping(dev, devnum) end
  return cached_walk(dev, devnum) or enumerate_features(dev, devnum)
end

local DEVICE_TYPES = { [0] = "keyboard", [1] = "other", [2] = "keyboard", [3] = "mouse", [4] = "mouse",
  [5] = "mouse", [6] = "other", [7] = "dongle", [8] = "headset", [9] = "other", [10] = "other",
  [11] = "other", [12] = "other", [13] = "other", [14] = "speaker", [15] = "other", [16] = "other",
  [17] = "other", [18] = "other", [19] = "other" }

local function optional_read(dev, devnum, index, func)
  local ok, reply = pcall(request, dev, devnum, index, func)
  if ok then return reply end
  if unreachable(reply) then error(reply, 0) end
end

local function device_identity(dev, devnum, features)
  local identity = {}
  local type_reply = features[DEVICE_NAME] and optional_read(dev, devnum, features[DEVICE_NAME], 0x20)
  if type_reply then identity.device_type = known(dev, "device type", DEVICE_TYPES, type_reply:byte(1) or 0) end
  local index = features[DEVICE_INFORMATION]
  local info = index and (dev.device_info or optional_read(dev, devnum, index, 0x00))
  if info then identity.unit_id = unit_id(info) end
  return identity
end

local function read_name(dev, devnum, features)
  local index = features[DEVICE_NAME] or features[DEVICE_FRIENDLY_NAME]
  local echoes_offset = features[DEVICE_NAME] == nil
  if not index then return nil end
  local length = request(dev, devnum, index, 0x00):byte(1) or 0
  if length == 0 then return nil end
  local out, offset = {}, 0
  while offset < length do
    local chunk = request(dev, devnum, index, 0x10, bytes(offset))
    if echoes_offset then chunk = chunk:sub(2) end
    chunk = chunk:sub(1, length - offset)
    if #chunk == 0 then break end
    out[#out + 1], offset = chunk, offset + #chunk
  end
  local name = table.concat(out):gsub("%z.*", "")
  return #name > 0 and name or nil
end

local UNNAMED_DEVICE = "Logitech HID++ Device"

local function branded(reported)
  if not reported then return UNNAMED_DEVICE end
  return reported:find("^Logi") and reported or ("Logitech " .. reported)
end

local function receiver_children(dev)
  local function device_type(kind) return paired_device_type(dev, kind) end
  if dev.receiver and dev.receiver.protocol == "bolt" then return bolt.children(dev, branded, device_type) end
  return hidpp1.receiver_children(dev, branded, device_type)
end

local function announce_slots(dev)
  send(dev, packet(DIRECT, 0x80, 0x02, bytes(0x02), false))
  local deadline, empties = halod.monotonic_ms() + DISPATCH_BUDGET_MS, 0
  while halod.monotonic_ms() < deadline and empties < MAX_EMPTY_WINDOWS do
    local reply = dev.transport:read_any(MAX_REPORT_BYTES)
    if #reply == 0 then
      empties = empties + 1
    elseif not hidpp_report(reply) then
      dev.transport:defer_event(reply)
    else
      empties = 0
      local devnum, sub = reply:byte(2), reply:byte(3)
      if sub == 0x41 and slot_number(devnum) then
        dev.slot_online[devnum] = ((reply:byte(5) or 0x40) & 0x40) == 0
      elseif devnum == DIRECT and ((sub == 0x80 and reply:byte(4) == 0x02)
          or (sub == 0x8f and reply:byte(4) == 0x80 and reply:byte(5) == 0x02)) then
        return
      else
        dev.transport:defer_event(reply)
      end
    end
  end
end

-- Receiver information (0x02B5 selector 0x03): bytes 2-5 serial, byte 7 the
-- number of pairing slots this receiver offers.
local function receiver_capacity(dev)
  local ok, info = pcall(v1_read, dev, DIRECT, 0x02b5, bytes(0x03))
  local slots = ok and info:byte(7) or 0
  return slot_number(slots) and slots or nil
end

local profiles = halod.require("lib.hidpp2.profiles")()
local device_profile = profiles.device_profile
local keyboard_with_remap = profiles.keyboard_with_remap
local discovered_keyboard = profiles.discovered_keyboard
local onboard_defaults = profiles.onboard_defaults
local function has(features, code) return features[code] ~= nil end

local VOLTAGE_CURVE = {
  { 100, 4186 }, { 90, 4067 }, { 80, 3989 }, { 70, 3922 },
  { 60, 3859 }, { 50, 3811 }, { 40, 3778 }, { 30, 3751 },
  { 20, 3717 }, { 10, 3671 }, { 5, 3646 }, { 2, 3579 }, { 0, 3500 },
}

local function voltage_percent(mv)
  if mv >= VOLTAGE_CURVE[1][2] then return 100 end
  if mv <= VOLTAGE_CURVE[#VOLTAGE_CURVE][2] then return 0 end
  for i = 1, #VOLTAGE_CURVE - 1 do
    local high, low = VOLTAGE_CURVE[i], VOLTAGE_CURVE[i + 1]
    if mv <= high[2] and mv >= low[2] then
      local span = high[2] - low[2]
      return low[1] + ((high[1] - low[1]) * (mv - low[2]) + span // 2) // span
    end
  end
  return 0
end

local UNIFIED_LEVELS = { [8] = 100, [4] = 50, [2] = 20, [1] = 5 }
local BATTERY_STATES = { [0] = "discharging", [1] = "charging", [2] = "charging", [3] = "full",
  [4] = "charging", [5] = "unknown", [6] = "unknown", [7] = "unknown" }
local ADC_STATUS = { [0x01] = "discharging", [0x03] = "charging", [0x07] = "full" }
local VOLTAGE_CHARGE_STATUS = { [0] = "charging", [1] = "full", [2] = "unknown" }

local HIDPP10_LEVELS = { [0] = 0, [1] = 5, [3] = 20, [5] = 50, [7] = 100 }
local HIDPP10_CHARGE = { [0x30] = "discharging", [0x50] = "charging", [0x90] = "full" }

local function hidpp10_battery_register(dev, devnum)
  for _, register in ipairs({ 0x0d, 0x07 }) do
    local ok, err = pcall(v1_read, dev, devnum, register)
    if ok then return register end
    local code, receiver = hidpp_error(err)
    if not receiver or code ~= 0x02 then error(err, 0) end
  end
end

local function hidpp10_battery(dev)
  local state = dev.hidpp10
  if not state.battery then return nil end
  local reply = v1_read(dev, state.devnum, state.battery)
  if state.battery == 0x0d then
    local percent, charge = reply:byte(1) or 0, (reply:byte(3) or 0) & 0xf0
    if percent > 100 then unknown_value(dev, "battery percentage", percent); return nil end
    return percent, known(dev, "battery charge state", HIDPP10_CHARGE, charge, "unknown")
  end
  local level, charging = reply:byte(1) or 0, reply:byte(2) or 0
  local status = charging == 0 and "discharging" or (charging & 0x21) == 0x21 and "charging"
    or (charging & 0x22) == 0x22 and "full" or nil
  if not status then unknown_value(dev, "battery charging state", charging); status = "unknown" end
  if status == "full" then return 100, status end
  if level == 0 and status == "charging" then return nil end
  local percent = known(dev, "battery level", HIDPP10_LEVELS, level)
  if not percent then return nil end
  return percent, status
end

local function battery_reading(dev)
  if dev.hidpp10 then return hidpp10_battery(dev) end
  local state = dev.hidpp
  if not state then return nil end
  local features, devnum = state.features, state.devnum
  if dev.solar and not features[UNIFIED_BATTERY] and not features[BATTERY_STATUS] then return solar.battery(dev) end
  local index = features[UNIFIED_BATTERY]
  if index then
    local reply = request(dev, devnum, index, 0x10)
    local level = reply:byte(1)
    if level then
      if level == 0 then level = known(dev, "battery level", UNIFIED_LEVELS, reply:byte(2) or 0, 0) end
      return math.min(level, 100), known(dev, "battery status", BATTERY_STATES, reply:byte(3) or 0, "unknown")
    end
  end
  index = features[BATTERY_STATUS]
  if index then
    local reply = request(dev, devnum, index, 0x00)
    local level = reply:byte(1) or 0
    local status = known(dev, "battery status", BATTERY_STATES, reply:byte(3) or 0, "unknown")
    if status == "full" then return 100, status end
    if status ~= "discharging" and level == 0 then return nil end
    return math.min(level, 100), status
  end
  index = features[ADC_MEASUREMENT] or features[BATTERY_VOLTAGE]
  if not index then return nil end
  local adc = features[ADC_MEASUREMENT] ~= nil
  local reply = request(dev, devnum, index, 0x00, bytes(0))
  local hi, low = reply:byte(1), reply:byte(2)
  if not hi or not low then return nil end
  local mv = (hi << 8) | low
  if mv == 0 then return nil end -- headset asleep
  local flags = reply:byte(3) or 0
  if adc and (flags & 0x01) == 0 then return nil end
  local status
  if adc then
    status = known(dev, "battery flags", ADC_STATUS, flags, "unknown")
  elseif (flags & 0x80) == 0 then
    status = "discharging"
  else
    status = known(dev, "battery charge status", VOLTAGE_CHARGE_STATUS, flags & 0x07, "unknown")
  end
  return voltage_percent(mv), status
end

local function dpi_list(dev, index)
  local reply = request(dev, dev.hidpp.devnum, index, 0x10, bytes(0))
  if reply:byte(1) ~= 0 then return {} end
  local raw, values, i = reply:sub(2, 15), {}, 1
  while i + 1 <= #raw do
    local value = (raw:byte(i) << 8) | raw:byte(i + 1)
    if value == 0 then break end
    if (value >> 13) == 7 then
      local step = value & 0x1fff
      if step == 0 or i + 3 > #raw or #values == 0 then return {} end
      local last = (raw:byte(i + 2) << 8) | raw:byte(i + 3)
      local current = values[#values] + step
      if last < values[#values] then return {} end
      while current < last do values[#values + 1], current = current, current + step end
      values[#values + 1], i = last, i + 4
    else
      values[#values + 1], i = value, i + 2
    end
  end
  table.sort(values)
  local out = {}
  for _, value in ipairs(values) do
    if value ~= out[#out] then out[#out + 1] = value end
  end
  return out
end

local function feature(dev, code, func, args, patient)
  local state = assert(dev.hidpp, "HID++ not initialized")
  local index = assert(state.features[code], "HID++ feature unavailable")
  return request(dev, state.devnum, index, func, args, patient)
end

local function patient_feature(dev, code, func, args)
  return feature(dev, code, func, args, true)
end

local function send_feature_packets(dev, packets)
  if #packets == 0 then return end
  if dev.transport:has_companion() then
    dev.transport:write_many_companion(packets)
  else
    dev.transport:write_many(packets)
  end
end

local function notify(dev, code, func, args)
  local state = assert(dev.hidpp, "HID++ not initialized")
  local index = assert(state.features[code], "HID++ feature unavailable")
  send(dev, packet(state.devnum, index, func | SW_ID, args, true))
end

local function confirm(what, requested, before, after)
  if after == requested then return end
  if type(requested) == "boolean" or after == before then error("the device kept the old " .. what, 0) end
end

local settings_api = {
  bytes = bytes, feature = feature, notify = notify, confirm = confirm, unknown_value = unknown_value,
  known = known, unreachable = unreachable, version_at_least = feature_version_at_least,
  sender = sender, synthetic = SYNTHETIC,
}
local pointer = halod.require("lib.hidpp2.pointer")(settings_api)
solar = halod.require("lib.hidpp2.solar")(settings_api)
local SETTINGS = {}
for _, module in ipairs({ halod.require("lib.hidpp2.wheel")(settings_api), pointer,
    halod.require("lib.hidpp2.hosts")(settings_api), halod.require("lib.hidpp2.keyboard")(settings_api),
    halod.require("lib.hidpp2.haptics")(settings_api), halod.require("lib.hidpp2.leds")(settings_api),
    halod.require("lib.hidpp2.illumination")(settings_api), halod.require("lib.hidpp2.gestures")(settings_api),
    solar }) do
  for _, setting in ipairs(module.settings) do SETTINGS[#SETTINGS + 1] = setting end
end

local function probe_settings(dev, declare)
  dev.setting_handlers = {}
  local function handle(key, fn) dev.setting_handlers[key] = fn end
  for _, setting in ipairs(SETTINGS) do
    if setting.probe then
      local ok, err = pcall(setting.probe, dev, declare, handle)
      if not ok then
        if unreachable(err) then error(err, 0) end
        log("logitech: setting probe failed: " .. tostring(err), "debug")
      end
    end
  end
end

local function setting_handler(dev, key)
  return dev.setting_handlers and dev.setting_handlers[key]
end

local pm = halod.require("lib.hidpp2.profile_mgmt")({
  bytes = bytes, feature = patient_feature, feature_id = PROFILE_MANAGEMENT,
  hidpp_error = hidpp_error,
})
local lighting = halod.require("lib.hidpp2.lighting")({
  bytes = bytes, packet = packet, request = request, feature = feature,
  send_feature_packets = send_feature_packets, sw_id = SW_ID, retry = retry, known = known, sender = sender,
  rgb_effects = RGB_EFFECTS, color_led_effects = COLOR_LED_EFFECTS,
  per_key_lighting_v2 = PER_KEY_LIGHTING_V2,
  profile_management = PROFILE_MANAGEMENT, pm = pm,
})
local resolve_native_effects = lighting.resolve_native_effects
local apply_native_effect = lighting.apply_native_effect
local discover_per_key_ids = lighting.discover_per_key_ids
local rgb_static_slots = lighting.rgb_static_slots
local color_led_zones = lighting.color_led_zones
local write_per_key_frame = lighting.write_per_key_frame
local write_per_key_pairs = lighting.write_per_key_pairs
local write_rgb_zone = lighting.write_rgb_zone
local restore_rgb_control = lighting.restore_rgb_control
local profile_managed = lighting.profile_managed
local KEYBOARD_COUNTRIES = { [1] = "u_s", [13] = "c_h", [14] = "i_t" }

local function keyboard_layout(dev)
  if not dev.hidpp.features[KEYBOARD_LAYOUT_2] then return "unknown" end
  return known(dev, "keyboard country", KEYBOARD_COUNTRIES, feature(dev, KEYBOARD_LAYOUT_2, 0x00):byte(1) or 0,
    "unknown")
end

local function current_report_rate(dev, index, ext)
  local devnum = dev.hidpp.devnum
  local connection = ext and bytes(devnum == DIRECT and 0 or 1) or nil
  return request(dev, devnum, index, ext and 0x20 or 0x10, connection):byte(1)
end

local function selected_report_rate(dev, rates)
  for i, option in ipairs(rates.options) do if option.wire == rates.current then return i - 1 end end
  unknown_value(dev, "report rate", rates.current or 0)
  return 0
end

local function report_rates(dev)
  local state = dev.hidpp
  local index, ext = state.features[EXT_REPORT_RATE], true
  if not index then index, ext = state.features[REPORT_RATE], false end
  if not index then return nil end
  local flags_reply = request(dev, state.devnum, index, ext and 0x10 or 0x00)
  local current = current_report_rate(dev, index, ext)
  local flags = ext and (((flags_reply:byte(1) or 0) << 8) | (flags_reply:byte(2) or 0)) or (flags_reply:byte(1) or 0)
  local labels = { "8ms", "4ms", "2ms", "1ms", "500µs", "250µs", "125µs" }
  local options = {}
  for bit = 0, ext and 6 or 7 do
    if (flags & (1 << bit)) ~= 0 then
      local wire = ext and bit or bit + 1
      options[#options + 1] = { id = tostring(wire), label = ext and labels[bit + 1] or (wire .. "ms"), wire = wire }
    end
  end
  return { index = index, ext = ext, current = current, options = options }
end

-- EQUALIZER (0x8310).  The info reply is [band_count, db_range, _, db_min,
-- db_max]; firmware uses zero min/max to mean the symmetric db range.  A
-- frequency reply has an echo byte followed by up to seven BE u16 values.
local function equalizer_read(dev)
  local state = assert(dev.hidpp, "HID++ not initialized")
  if not has(state.features, EQUALIZER) then return nil end
  local info = feature(dev, EQUALIZER, 0x00)
  local count = info:byte(1) or 0
  if count == 0 then return nil end
  local span, raw_min, raw_max = info:byte(2) or 0, info:byte(4) or 0, info:byte(5) or 0
  local min = raw_min >= 0x80 and raw_min - 0x100 or raw_min
  local max = raw_max >= 0x80 and raw_max - 0x100 or raw_max
  if min == 0 and max == 0 then min, max = -span, span end
  local freqs = {}
  for start = 0, count - 1, 7 do
    local reply = feature(dev, EQUALIZER, 0x10, bytes(start))
    local remaining = math.min(7, count - start)
    for band = 0, remaining - 1 do
      local hi, lo = reply:byte(2 + band * 2), reply:byte(3 + band * 2)
      if hi and lo then freqs[#freqs + 1] = (hi << 8) | lo end
    end
  end
  local levels = feature(dev, EQUALIZER, 0x20, bytes(0))
  local bands = {}
  for i = 1, count do
    local raw = levels:byte(i) or 0
    local value = raw >= 0x80 and raw - 0x100 or raw
    local hz = freqs[i]
    local label
    if hz then
      if hz >= 1000 and hz % 1000 == 0 then label = (hz // 1000) .. " kHz"
      elseif hz >= 1000 then label = string.format("%.1f kHz", hz / 1000)
      else label = hz .. " Hz" end
    else label = "Band " .. i end
    bands[#bands + 1] = { index = i - 1, label = label, min = min, max = max, step = 1, value = value }
  end
  local presets, selected = {{ id = "custom", label = "Custom", is_custom = true, is_firmware = false }}, 0
  for _, preset in ipairs(dev.profile.eq_presets or profiles.eq_presets(freqs)) do
    if #preset.bands == count then
      presets[#presets + 1] = { id = preset.id, label = preset.label, is_custom = false,
        is_firmware = false, bands = preset.bands }
      local same = true
      for i = 1, count do if preset.bands[i] ~= bands[i].value then same = false; break end end
      if same and selected == 0 then selected = #presets - 1 end
    end
  end
  local result = { presets = presets, selected_preset = selected, bands = bands, editable = true }
  dev.equalizer = { min = min, max = max, count = count, result = result }
  return result
end

local onboard = halod.require("lib.hidpp2.onboard")({
  bytes = bytes, feature = feature, feature_id = ONBOARD_PROFILES,
  restore_rgb_control = restore_rgb_control, unanswered = unanswered, asleep = ASLEEP,
})
local fkc = halod.require("lib.hidpp2.fkc")({
  bytes = bytes, feature = feature, request = request,
  feature_id = FULL_KEY_CUSTOMIZATION, control_list = CONTROL_LIST,
})

local function active_profile(dev)
  local state = dev.pm or pm.refresh(dev)
  local id = pm.active_profile(state) or error("device has no onboard profile")
  local profile = state.profiles[id]
  return state, id, profile, profile.parsed
    or error(state.layout_known and "onboard profile could not be decoded"
      or "onboard profile layout is not one the plugin can edit")
end

local callbacks

-- Reloads the profile so the firmware picks up a changed file. Activation
-- hands the LEDs back to the profile, so the claim is renewed and the
-- selected host lighting is played again.
local function activate_profile(dev, state, id, reclaim)
  pm.activate_profile(dev, state, id)
  state.mode = pm.mode(dev)
  if reclaim == false or not dev.lighting or not dev.lighting.host then return end
  restore_rgb_control(dev)
  if dev.lighting.last_state then callbacks.apply(dev, dev.lighting.last_state) end
end

-- Writes the LED records of the active profile and makes the firmware reload
-- it; an unchanged profile is left running.
local function profile_lighting(dev, records, flags, reclaim)
  local state, id, profile, p = active_profile(dev)
  for index, record in pairs(records) do p.leds[index] = record end
  p.flags = flags
  local data = pm.serialize_profile(p)
  if data == profile.data then return end
  pm.write_profile(dev, state, id, data)
  activate_profile(dev, state, id, reclaim)
end

local function next_file_id(dir)
  local id = 0
  for _, e in ipairs(dir.entries) do if e.id > id then id = e.id end end
  return id + 1
end

local LAYER_NAMES = { [fkc.LAYER_BASE] = "base", [fkc.LAYER_FN] = "Fn", [fkc.LAYER_GSHIFT] = "G-shift" }

-- The taken-over keys live in FULL_KEY_CUSTOMIZATION preset files, one per
-- layer, named by the active profile's 0x1b05 references in layer order.
-- `layers` maps a layer to its rows by control-list index.
local function write_fkc_presets(dev, layers)
  local state, id, _, p = active_profile(dev)
  dev.fkc.rows, dev.fkc.files = dev.fkc.rows or {}, dev.fkc.files or {}
  local written, profile_changed = {}, false
  for layer = fkc.LAYER_BASE, fkc.LAYER_GSHIFT do
    -- A layer written before stays in step when its last row goes.
    if layers[layer] or dev.fkc.files[layer] then
      local slot = pm.ref_index(state, pm.FKC_TYPE, layer + 1)
        or error(string.format("onboard profile has no %s layer preset", LAYER_NAMES[layer]))
      local data, by_index = fkc.preset(layers[layer] or {})
      dev.fkc.rows[layer] = by_index
      if data ~= dev.fkc.files[layer] then
        local unreferenced = pm.unreferenced_entry(state, pm.FKC_TYPE)
        local file_id = p.refs[slot] or unreferenced and unreferenced.id or next_file_id(state.user)
        local entry = pm.write_entry(dev, state, file_id, pm.FKC_TYPE, data)
        dev.fkc.files[layer] = data
        if p.refs[slot] ~= file_id then p.refs[slot] = file_id; profile_changed = true end
        written[#written + 1] = { id = file_id, entry = entry }
      end
    end
  end
  if profile_changed then pm.write_profile(dev, state, id, pm.serialize_profile(p)) end
  if #written == 0 then return end
  if not fkc.enabled(dev) then fkc.set_enabled(dev, true) end
  -- The firmware runs a preset only once the preset file itself is configured,
  -- and reloading the profile (or re-entering host mode) drops it again, so
  -- the presets are configured last.
  activate_profile(dev, state, id)
  for _, file in ipairs(written) do
    pm.activate(dev, pm.FKC_TYPE, file.id, file.entry.length, file.entry.crc)
  end
end
local onboard_mode = onboard.mode
local set_onboard_mode = onboard.set_mode
local with_sector_crc = onboard.with_sector_crc
local read_sector = onboard.read_sector
local write_sector = onboard.write_sector
local patch_sector_dpi = onboard.patch_sector_dpi
local refresh_onboard = onboard.refresh
local onboard_status = onboard.status
local restore_profile = onboard.restore_profile
local set_signature = onboard.set_signature
local remap = halod.require("lib.hidpp2.remap")({
  bytes = bytes, request = request, feature = feature, direct = DIRECT, sender = sender,
  spy_button = profiles.spy_button, reprog_controls_v4 = REPROG_CONTROLS_V4, gkey = GKEY,
  mouse_button_spy = MOUSE_BUTTON_SPY,
  full_key_customization = FULL_KEY_CUSTOMIZATION, control_list = CONTROL_LIST,
  fkc = fkc, write_fkc_presets = write_fkc_presets,
  persistent_remap = PERSISTENT_REMAP, synthetic = SYNTHETIC, is_synthetic = is_synthetic, confirm = confirm,
})
SETTINGS[#SETTINGS + 1] = remap.setting
local remap_buttons = remap.buttons
local set_remap_mapping = remap.set_mapping
local button_events = remap.events
-- The firmware's signature pair in the active profile, if the profile carries one.
local function profile_signature(dev)
  local state = dev.pm
  local id = state and pm.active_profile(state)
  local p = id and state.profiles[id].parsed
  if not p then return nil end
  local active, inactive = pm.signature(p)
  if not active then return nil end
  return { active = active, inactive = inactive, params = p.leds[1].params }
end

local function signature_params(params, defaults)
  local function rgb(c, offset)
    if type(c) ~= "table" then return defaults[offset + 1], defaults[offset + 2], defaults[offset + 3] end
    return c.r or 0, c.g or 0, c.b or 0
  end
  local r1, g1, b1 = rgb(params.color1 or params.color, 0)
  local r2, g2, b2 = rgb(params.color2, 3)
  local brightness = math.floor(math.max(1, math.min(100, params.brightness or defaults[9] or 100)) + 0.5)
  return { r1, g1, b1, r2, g2, b2, 0, 0, brightness, 0 }
end

local function set_sensor_dpi(dev, dpi)
  if dev.extended_dpi then return pointer.extended_dpi.set(dev, dpi) end
  local index = dev.hidpp and dev.hidpp.features[ADJUSTABLE_DPI]
  if not index then error("ADJUSTABLE_DPI unavailable") end
  retry(request, dev, dev.hidpp.devnum, index, 0x30, bytes(0, (dpi >> 8) & 0xff, dpi & 0xff))
  dev.current_dpi = dpi
end

-- The DPI the active onboard profile's current step selects.
local function profile_dpi(state)
  return state.profile_steps[(state.current_index or 0) + 1]
end
local function write_eq_bands(dev, values)
  local eq = dev.equalizer or equalizer_read(dev)
  if not eq then error("EQUALIZER unavailable") end
  if #values ~= eq.count then error("expected " .. eq.count .. " EQ band values") end
  local out = { 0x02 }
  local applied = {}
  for i = 1, eq.count do
    local v = math.max(eq.min, math.min(eq.max, math.floor(values[i] + 0.5)))
    out[#out + 1] = v & 0xff
    applied[i] = v
  end
  feature(dev, EQUALIZER, 0x30, bytes(table.unpack(out)))
  for i = 1, eq.count do eq.result.bands[i].value = applied[i] end
end

local function hidpp10_device(err)
  local code, receiver = hidpp_error(err)
  return receiver and code == 0x01 and tostring(err):find("feature index 0x00", 1, true) ~= nil
end

local function describe_hidpp10(dev, devnum)
  dev.hidpp10 = { devnum = devnum, battery = hidpp10_battery_register(dev, devnum) }
  return { ok = true, model = dev.match.name or UNNAMED_DEVICE,
    device_type = paired_device_type(dev, dev.match.kind),
    capabilities = dev.hidpp10.battery and { "battery", "connection" } or { "connection" } }
end

local function declined(dev, reason)
  log("logitech: " .. reason, "trace")
  if dev.match.vendor_wide then return { ok = false, retry = false } end
  return { ok = false }
end

local function describe_device(dev)
  -- Direct USB devices use 0xff. Receiver children are added through the
  -- controller-discovery path and carry their paired slot in dev.match.index.
  -- A receiver is only the transport root; paired slot children are the
  -- actual devices. Direct devices retain 0xff.
  dev.receiver = not dev.match.key and RECEIVERS[dev.match.pid] or nil
  if dev.receiver then
    -- Set wireless (0x000100) and software-present (0x000800) notification
    -- flags without clearing bits other software enabled.
    local ok, flags = pcall(v1_read, dev, DIRECT, 0x0000)
    local f0, f1, f2 = 0, 0, 0
    if ok then f0, f1, f2 = flags:byte(1) or 0, flags:byte(2) or 0, flags:byte(3) or 0 end
    if (f1 & 0x09) ~= 0x09 then v1_write(dev, DIRECT, 0x0000, bytes(f0, f1 | 0x09, f2), true) end
    local family = dev.receiver
    dev.receiver = { name = family.name, protocol = family.protocol,
      max_slots = family.protocol ~= "bolt" and receiver_capacity(dev) or family.max_slots }
    dev.slot_online = {}
    pcall(announce_slots, dev)
    return { ok = true, model = dev.receiver.name, device_type = "dongle", capabilities = { "pairing" } }
  end
  local devnum = tonumber(dev.match.key) or dev.match.index or DIRECT
  -- A cold direct device can take longer than one transport window to
  -- answer its first ROOT request.
  local found, walk = pcall(retry, discover, dev, devnum)
  if not found then
    if devnum ~= DIRECT and hidpp10_device(walk) then return describe_hidpp10(dev, devnum) end
    error(walk, 0)
  end
  local features = walk.features
  dev.hidpp = { devnum = devnum, features = features, versions = walk.versions }
  local profile = device_profile(dev)
  dev.profile = profile
  local layout
  local name = read_name(dev, devnum, features) or UNNAMED_DEVICE
  local identity = device_identity(dev, devnum, features)
  dev.hidpp.unit_id = identity.unit_id
  if identity.unit_id then known_tables[identity.unit_id] = walk end

  local result = { ok = true, model = name, device_type = identity.device_type, capabilities = {},
    controls = { ranges = {}, choices = {}, booleans = {}, actions = {} } }
  local function capability(name) result.capabilities[#result.capabilities + 1] = name end
  -- Declares a range, choice or boolean control with its current value.
  local function declare(kind, control, value)
    local list = result.controls[kind]
    list[#list + 1] = control
    if value ~= nil then
      result[kind] = result[kind] or {}
      result[kind][control.key] = value
    end
  end
  local function per_key_channel(led_ids)
    local keyboard, form_factor = discovered_keyboard(led_ids, profile)
    if keyboard then
      layout = keyboard_layout(dev)
      keyboard.detected_language = layout
      if profile.gkeys_on_function_row or dev.remap.backend == "fkc" then
        keyboard_with_remap(keyboard, dev.remap.backend, dev.remap.buttons)
      end
      result.keyboard = keyboard
      capability("keyboard_layout")
    end
    return { id = "zone_0", name = keyboard and "Keys" or "Lighting",
      topology = keyboard and "keyboard" or "linear",
      led_count = #led_ids, led_ids = led_ids,
      keyboard_form_factor = keyboard and form_factor or nil,
      keyboard_layout = layout }
  end
  -- Declare only capabilities actually advertised by the feature table.
  -- Their packet implementations are added below as the corresponding
  -- protocol codecs are ported; this keeps unknown devices inert rather than
  -- advertising controls that their firmware cannot service.
  if has(features, ONBOARD_PROFILES) then
    local state = refresh_onboard(dev)
    declare("booleans", { key = "host_mode", label = "Host mode", category = "Onboard Memory" }, state.mode == 2)
    if #state.directory > 0 then capability("onboard_profiles") end
  elseif has(features, PROFILE_MANAGEMENT) then
    local state = pm.refresh(dev)
    if next(state.profiles) then capability("onboard_profiles") end
  end
  local available, extended_dpi = {}, nil
  if has(features, ADJUSTABLE_DPI) then
    available = dpi_list(dev, features[ADJUSTABLE_DPI])
  elseif has(features, EXTENDED_DPI) then
    available, extended_dpi = pointer.extended_dpi.read(dev)
    available = available or {}
  end
  if #available > 0 then
    local dpi = extended_dpi
    if not dpi then
      local current = request(dev, devnum, features[ADJUSTABLE_DPI], 0x20)
      dpi = #current >= 3 and ((current:byte(2) << 8) | current:byte(3))
          or (#current >= 2 and ((current:byte(1) << 8) | current:byte(2))) or 0
      if dpi == 0 and #current >= 5 then dpi = (current:byte(4) << 8) | current:byte(5) end
    end
    local profile_steps = dev.onboard and dev.onboard.profile_steps or {}
    dev.software_dpi_steps = { table.unpack(#profile_steps > 0 and profile_steps or available) }
    dev.available_dpis, dev.current_dpi = available, dpi
    if dev.onboard then
      for i, value in ipairs(profile_steps) do
        if value == dpi then dev.onboard.current_index = i - 1; break end
      end
    end
    result.dpi = callbacks.dpi_status(dev)
    capability("dpi")
  end
  local buttons = remap_buttons(dev)
  local rates = report_rates(dev)
  if rates and #rates.options > 0 then
    dev.report_rates = rates
    local selected = selected_report_rate(dev, rates)
    declare("choices", { key = "report_rate", label = "Report rate", options = rates.options,
      default = selected, category = "Performance" }, selected)
  end
  if has(features, RGB_EFFECTS) then
    local count = request(dev, devnum, features[RGB_EFFECTS], 0x00, bytes(0xff, 0xff, 0)):byte(3) or 0
    if count > 0 then
      local static_slots, effect_slots, locations = rgb_static_slots(dev, features[RGB_EFFECTS], count)
      local led_ids = has(features, PER_KEY_LIGHTING_V2)
        and discover_per_key_ids(dev, features[PER_KEY_LIGHTING_V2], profile.led_order) or {}
      local wire = #led_ids > 0 and "per_key" or "rgb_effects"
      local native, native_descriptors = resolve_native_effects(effect_slots)
      dev.lighting = { wire = wire, channels = count, static_slots = static_slots,
        effect_slots = effect_slots, native = native, led_ids = led_ids }
      result.channels = {}
      if #led_ids > 0 then
        result.channels[1] = per_key_channel(led_ids)
      else
        for zone = 0, count - 1 do result.channels[#result.channels + 1] = {
          id = "zone_" .. zone, name = lighting.zone_name(dev, locations[zone]) or ("Zone " .. (zone + 1)),
          topology = "linear", led_count = 1 } end
      end
      -- The firmware's own signature animation lives in the onboard profile's
      -- LED records, not in the RGB_EFFECTS table.
      if dev.onboard and dev.onboard.signature_active then
        native_descriptors[#native_descriptors + 1] = {
          id = "signature", name = profile.signature_name or "Signature",
          params = {{ id = "brightness", label = "Brightness",
            kind = { kind = "range", min = 1, max = 100, step = 1 }, default = 100 }},
        }
      end
      -- A tag-managed profile keeps the firmware's two-colour signature in
      -- its first LED record.
      local signature = dev.pm and profile_signature(dev)
      if signature then
        local p = signature.params
        native_descriptors[#native_descriptors + 1] = {
          id = "signature", name = profile.signature_name or "Signature",
          params = {
            { id = "color1", label = "Primary Color", kind = { kind = "color" },
              default = { r = p[1], g = p[2], b = p[3] } },
            { id = "color2", label = "Second Color", kind = { kind = "color" },
              default = { r = p[4], g = p[5], b = p[6] } },
            { id = "brightness", label = "Brightness",
              kind = { kind = "range", min = 1, max = 100, step = 1 }, default = p[9] > 0 and p[9] or 100 },
          },
        }
      end
      result.native_effects = native_descriptors
      restore_rgb_control(dev)
      if profile_managed(dev) then
        declare("booleans", { key = "host_mode", label = "Host mode", category = "Onboard Memory" }, true)
      end
      capability("lighting")
    end
  elseif has(features, COLOR_LED_EFFECTS) then
    local count = request(dev, devnum, features[COLOR_LED_EFFECTS], 0x00):byte(1) or 0
    if count > 0 then
      local channels, static_slots, effect_slots =
        color_led_zones(dev, features[COLOR_LED_EFFECTS], count, profile.zone_names)
      local native, native_descriptors = resolve_native_effects(effect_slots)
      dev.lighting = { wire = "color_led", channels = count, static_slots = static_slots,
        effect_slots = effect_slots, native = native, led_ids = {} }
      result.channels = channels
      result.native_effects = native_descriptors
      feature(dev, COLOR_LED_EFFECTS, 0x80, bytes(1))
      capability("lighting")
    end
  elseif has(features, PER_KEY_LIGHTING_V2) then
    local led_ids = discover_per_key_ids(dev, features[PER_KEY_LIGHTING_V2], profile.led_order)
    if #led_ids > 0 then
      dev.lighting = { wire = "per_key", channels = 1, static_slots = { 0 }, led_ids = led_ids }
      result.channels = { per_key_channel(led_ids) }
      capability("lighting")
    end
  end
  if has(features, SIDETONE) then
    local level = feature(dev, SIDETONE, 0x00):byte(1) or 0
    declare("ranges", { key = "sidetone", label = "Sidetone", min = 0, max = 100, step = 1,
      default = level, category = "Audio" }, level)
  end
  if has(features, EQUALIZER) then equalizer_read(dev); capability("equalizer") end
  if has(features, BASS_TONE) then
    local level = feature(dev, BASS_TONE, 0x00):byte(1) or 0
    dev.bass_tone = true
    declare("ranges", { key = "bass_tone", label = profile.bass_label or "Bass", min = 0, max = 100, step = 1,
      default = level, category = "Audio" }, level)
  end
  -- Only the audio products' vendor collection lacks a short report, so the
  -- long-only switch identifies them without a model list.
  if has(features, ADC_MEASUREMENT) and dev.long_only then
    -- Auto power-off timer in minutes (0x10 get / 0x20 set).
    local ok, reply = pcall(feature, dev, ADC_MEASUREMENT, 0x10)
    local minutes = ok and reply:byte(1) or nil
    if minutes and minutes > 0 then
      dev.power_off_timer = true
      declare("ranges", { key = "power_off_timer", label = "Auto Power Off (min)", min = 1, max = 60,
        step = 1, default = minutes, category = "Power" }, minutes)
    end
  end
  if has(features, HIRES_WHEEL) then
    local caps = feature(dev, HIRES_WHEEL, 0x00)
    local mode = feature(dev, HIRES_WHEEL, 0x10):byte(1) or 0
    dev.hires = { has_invert = ((caps:byte(2) or 0) & 0x08) ~= 0, mode = mode }
    if dev.hires.has_invert then
      declare("booleans", { key = "hires_invert", label = "Scroll Wheel Direction", category = "Scroll Wheel" })
    end
    declare("booleans", { key = "hires_resolution", label = "Scroll Wheel Resolution", category = "Scroll Wheel" })
    declare("booleans", { key = "hires_diversion", label = "Scroll Wheel Diversion", category = "Scroll Wheel" })
  end
  if has(features, BRIGHTNESS_CONTROL) then
    local info = feature(dev, BRIGHTNESS_CONTROL, 0x00)
    local max = #info >= 2 and ((info:byte(1) << 8) | info:byte(2)) or 100
    local min = #info >= 6 and ((info:byte(5) << 8) | info:byte(6)) or 0
    local level_reply = feature(dev, BRIGHTNESS_CONTROL, 0x10)
    local level = #level_reply >= 2 and ((level_reply:byte(1) << 8) | level_reply:byte(2)) or max
    local has_on_off = ((info:byte(4) or 0) & 0x04) ~= 0
    dev.brightness = { has_on_off = has_on_off }
    declare("ranges", { key = "brightness", label = "Brightness", min = min, max = max, step = 1,
      default = level, category = "Lighting" }, level)
    if has_on_off then
      dev.brightness.on = ((feature(dev, BRIGHTNESS_CONTROL, 0x30):byte(1) or 0) & 1) ~= 0
      declare("booleans", { key = "brightness_on", label = "Keyboard Brightness", category = "Keyboard" })
    end
  end
  probe_settings(dev, declare)
  local remap_list = {}
  for _, button in ipairs(buttons) do remap_list[#remap_list + 1] = button end
  for _, setting in ipairs(SETTINGS) do
    if setting.buttons then setting.buttons(dev, remap_list) end
  end
  if #remap_list > 0 then
    local exposed, defaults = {}, {}
    for _, button in ipairs(remap_list) do exposed[button.cid] = true end
    local spy_profile = dev.remap.backend == "spy" and dev.onboard and dev.onboard.profile
    for _, mapping in ipairs(profile.defaults or onboard_defaults(spy_profile, buttons)) do
      if exposed[mapping.cid] then defaults[#defaults + 1] = mapping end
    end
    -- Firmware ignores per-control divert while a mouse is in onboard mode;
    -- remap only takes effect in host mode. See docs/hidpp2.md.
    result.key_remap = { buttons = remap_list, requires_host_mode = dev.onboard ~= nil,
      default_mappings = defaults }
    capability("key_remap")
  end
  if has(features, UNIFIED_BATTERY) or has(features, BATTERY_STATUS) or has(features, ADC_MEASUREMENT)
      or has(features, BATTERY_VOLTAGE) or has(features, SOLAR_DASHBOARD) then
    capability("battery")
  end
  if dev.match.key or has(features, WIRELESS_DEVICE_STATUS) then
    capability("connection")
  end
  if #result.controls.ranges > 0 or #result.controls.choices > 0
      or #result.controls.booleans > 0 or #result.controls.actions > 0 then
    capability("controls")
  end
  if dev.direct_link and #result.capabilities == 0 then
    return declined(dev, "no supported HID++ 2.0 feature on this node")
  end
  return result
end

local function release_on_close(dev)
  for _, setting in ipairs(SETTINGS) do
    if setting.close and dev.hidpp then
      local ok, err = pcall(setting.close, dev)
      if not ok then log("logitech: setting release failed: " .. tostring(err), "debug") end
    end
  end
  if not dev.lighting or dev.lighting.host == false then return end
  -- Host-owned LEDs stay dark without a host, e.g. at the login screen.
  if profile_managed(dev) then
    pcall(lighting.release_rgb_control, dev)
  elseif dev.lighting.wire ~= "color_led" and dev.hidpp.features[RGB_EFFECTS] then
    pcall(feature, dev, RGB_EFFECTS, 0x50, bytes(1, 0, 0))
  end
end

local function pairing_command(dev, args)
  local ok, err = pcall(v1_write, dev, DIRECT, 0x00b2, args, true)
  if ok then return end
  local code, receiver = hidpp_error(err)
  if receiver and code == 0x05 then error("no free pairing slot on the receiver", 0) end
  error(err, 0)
end

local function known_slot(dev, slot)
  for _, child in ipairs(dev.pairing_children or {}) do
    if child.index == slot then return true end
  end
  return false
end

local RESCAN_SETTLE_MS = 5000

local function request_rescan(dev)
  local now = halod.monotonic_ms()
  if dev.rescan_requested_at and now - dev.rescan_requested_at < RESCAN_SETTLE_MS then return nil end
  dev.rescan_requested_at = now
  return true
end

local SETTING_BROADCASTS = {
  [BATTERY_STATUS] = {
    announced = function(report) return (report:byte(4) >> 4) == 0 end,
    reread = function(dev)
      if dev.hidpp.features[UNIFIED_BATTERY] then return false end
      battery_reading(dev)
      return true
    end,
  },
  [EXT_REPORT_RATE] = {
    announced = function(report) return (report:byte(4) >> 4) == 0 end,
    reread = function(dev)
      local rates = dev.report_rates
      if not rates or not rates.ext then return false end
      rates.current = current_report_rate(dev, rates.index, true)
      return true
    end,
  },
}

for _, setting in ipairs(SETTINGS) do
  for code, broadcast in pairs(setting.broadcasts or {}) do SETTING_BROADCASTS[code] = broadcast end
end

local function setting_changed(dev, report)
  local state = dev.hidpp
  if not state or sender(dev, report) ~= state.devnum then return nil end
  for code, setting in pairs(SETTING_BROADCASTS) do
    if state.features[code] == report:byte(3) then
      if (report:byte(4) & 0x0f) == 0 and not setting.announced(report) then return nil end
      local ok, changed = pcall(setting.reread, dev, report)
      if not ok then log("logitech: setting re-read failed: " .. tostring(changed), "debug") end
      return ok and changed and { state_changed = true } or nil
    end
  end
end

local BOLT_NOTIFICATIONS = { [0x4d] = true, [0x4f] = true, [0x53] = true, [0x54] = true }

local function bolt_receiver(dev)
  return dev.receiver ~= nil and dev.receiver.protocol == "bolt"
end

local function paired_type(dev)
  return function(kind) return paired_device_type(dev, kind) end
end

callbacks = {
  event_source = function(event)
    local report = event.report
    if not hidpp_report(report) then return false end
    local sub = report:byte(3)
    -- The low bit of byte 4 is data for HID++ 1.0 pairing-lock (0x4a),
    -- not a HID++ 2.0 software id. Route receiver lifecycle notifications
    -- before applying the reply filter or the lock-open event gets dropped.
    if sub == 0x4a or sub == 0x41 then return 0 end
    if report:byte(2) == DIRECT and BOLT_NOTIFICATIONS[sub] then return 0 end
    -- Replies/ACKs carry our non-zero software-id nibble. They are not input
    -- notifications and must not queue behind animation frames.
    if sub >= 0x80 or (report:byte(4) & 0x0f) == SW_ID then return false end
    -- Receiver lifecycle notifications belong to the physical root even when
    -- a 0x41 connection event carries the newly allocated child devnum.
    local devnum = report:byte(2)
    return slot_number(devnum) and devnum or 0
  end,
  enumerate_controllers = function(dev)
    dev.rescan_requested_at = nil
    local children = receiver_children(dev)
    -- Pairing status is serialized for every GUI state frame. Keep the result
    -- of the explicit discovery/reconciliation pass so serialization does not
    -- re-enumerate the receiver over HID on the shared RGB/event worker.
    dev.pairing_children = children
    return children
  end,
  start_pairing = function(dev, timeout_secs)
    if not dev.receiver then error("pairing is receiver-only") end
    if bolt_receiver(dev) then return bolt.start(dev, timeout_secs) end
    pairing_command(dev, bytes(0x01, 0, math.min(255, timeout_secs)))
    dev.pairing_state, dev.pairing_error, dev.pairing_linked = "listening", nil, nil
  end,
  stop_pairing = function(dev)
    if not dev.receiver then error("pairing is receiver-only") end
    if bolt_receiver(dev) then return bolt.stop(dev) end
    v1_write(dev, DIRECT, 0x00b2, bytes(0x02, 0, 0))
    dev.pairing_state, dev.pairing_error = "idle", nil
  end,
  pair_candidate = function(dev, id)
    if not bolt_receiver(dev) then error("this receiver pairs whichever device announces itself") end
    bolt.pick(dev, id)
  end,
  unpair = function(dev, slot)
    if not dev.receiver then error("pairing is receiver-only") end
    if bolt_receiver(dev) then bolt.unpair(dev, slot) else pairing_command(dev, bytes(0x03, slot)) end
    dev.pairing_state = "idle"
    if dev.slot_online then dev.slot_online[slot] = nil end
    if dev.pairing_children then
      local remaining = {}
      for _, child in ipairs(dev.pairing_children) do
        if child.index ~= slot then remaining[#remaining + 1] = child end
      end
      dev.pairing_children = remaining
    end
  end,
  pairing_status = function(dev)
    if not dev.receiver then error("pairing is receiver-only") end
    if bolt_receiver(dev) then bolt.expire(dev) end
    local children = dev.pairing_children or {}
    local slots = {}
    for _, child in ipairs(children) do
      slots[#slots + 1] = { slot = child.index, device_id = child.id, name = child.name,
        connected = dev.slot_online ~= nil and dev.slot_online[child.index] == true }
    end
    return bolt.status(dev, { state = dev.pairing_state or "idle", error = dev.pairing_error,
      max_slots = dev.receiver.max_slots, slots = slots })
  end,
  initialize = function(dev)
    if dev.match.vendor_wide and not dev.match.key and RECEIVERS[dev.match.pid] then
      return declined(dev, "a receiver is driven only through its own device entry")
    end
    local long_only = long_only_collection(dev.match)
    dev.long_only = long_only or nil
    dev.direct_link = (not dev.match.key and not dev.match.index and not RECEIVERS[dev.match.pid]) or nil
    dev.probe_deadline = dev.direct_link and halod.monotonic_ms() + PROBE_BUDGET_MS or nil
    dev.hidpp_answered = nil
    local ok, result = pcall(describe_device, dev)
    dev.probe_deadline = nil
    if ok then return result end
    if relayed(result) then return declined(dev, "HID++ replies on this node come from a receiver slot") end
    -- A powered-off device stays enumerated through its dongle: a receiver
    -- answers for an absent slot with its own error, an audio dongle with a
    -- device error or a refused write, and Linux may answer ROOT from cache
    -- and fail on a later request.
    local code, receiver = hidpp_error(result)
    local refused = tostring(result):find("HID write error", 1, true) ~= nil
    local off = long_only and (code == 0x05 or refused)
    if not off and dev.direct_link and not dev.hidpp_answered and (unreachable(result) or receiver or refused) then
      return declined(dev, "no HID++ 2.0 answer on this node: " .. tostring(result))
    end
    off = off or unreachable(result) or (receiver and (code == 0x04 or code == 0x08 or code == 0x09))
    if not off then error(result, 0) end
    log("logitech: device is not powered on: " .. tostring(result), "trace")
    return { ok = false }
  end,

  -- Exported callbacks deliberately use the same feature helper, so packet
  -- framing remains protocol-correct as each former native feature is ported.
  get_batteries = function(dev)
    local ok, level, status = pcall(battery_reading, dev)
    if not ok or not level then return {} end
    return {{ key = "battery", label = "Battery", level = level, status = status }}
  end,
  connection_status = function(dev)
    -- A receiver child is necessarily reached through the wireless receiver.
    -- Direct HID++ collections are not claimed as wireless merely because a
    -- product also has a wireless SKU; that is the native transport policy.
    if dev.match.key then return { connection_type = "wireless" } end
    if dev.hidpp and dev.hidpp.features[WIRELESS_DEVICE_STATUS] then
      return { connection_type = "wired" }
    end
    return nil
  end,
  event = function(dev, event)
    if event.transport ~= "hid" then return nil end
    local report_devnum, sub = sender(dev, event.report), event.report:byte(3)
    if bolt_receiver(dev) then
      local outcome = bolt.expire(dev) or nil
      outcome = bolt.event(dev, event.report, branded, paired_type(dev)) or outcome
      if outcome then return outcome end
    end
    if dev.receiver then
      if sub == 0x4a then
        local open = ((event.report:byte(4) or 0) & 0x01) ~= 0
        local code = event.report:byte(5) or 0
        if open then
          dev.pairing_state, dev.pairing_error = "listening", nil
          return { state_changed = true }
        elseif code == 0 and dev.pairing_linked then
          dev.pairing_linked = nil
          v1_write(dev, DIRECT, 0x0002, bytes(0x02))
          dev.pairing_state, dev.pairing_error = "paired", nil
          return { state_changed = true, children_changed = true }
        elseif code == 0 and dev.pairing_state == "listening" then
          dev.pairing_state, dev.pairing_error = "error", "no device paired before the pairing window closed"
          return { state_changed = true }
        elseif code == 0 then
          dev.pairing_state, dev.pairing_error = "idle", nil
          return { state_changed = true }
        else
          local errors = {
            [1] = "no device found before the pairing window closed",
            [2] = "pairing is not supported by this receiver",
            [3] = "no free pairing slot on the receiver",
            [6] = "the pairing sequence timed out",
          }
          dev.pairing_state = "error"
          dev.pairing_error = errors[code] or string.format("pairing failed (0x%02x)", code)
          return { state_changed = true }
        end
      elseif sub == 0x41 then
        local online = ((event.report:byte(5) or 0x40) & 0x40) == 0
        dev.slot_online = dev.slot_online or {}
        dev.slot_online[report_devnum] = online
        local known = known_slot(dev, report_devnum)
        if dev.pairing_state == "listening" and online and not known then
          dev.pairing_state, dev.pairing_error, dev.pairing_linked = "paired", nil, true
        end
        return { state_changed = true, children_changed = (online or not known) and request_rescan(dev) or nil }
      end
    end
    local setting = setting_changed(dev, event.report)
    if setting then return setting end
    if ((event.report:byte(4) or 0) & 0x0f) ~= 0 then return nil end
    if dev.onboard and report_devnum == dev.hidpp.devnum
        and sub == dev.hidpp.features[ONBOARD_PROFILES] then
      local address = event.report:byte(4)
      if address == 0x10 then
        local index = event.report:byte(5)
        if index and dev.onboard.profile_steps[index + 1] then
          dev.onboard.current_index = index
          dev.current_dpi = dev.onboard.profile_steps[index + 1]
          return { state_changed = true }
        end
      elseif address == 0 then
        dev.current_dpi = profile_dpi(refresh_onboard(dev)) or dev.current_dpi
        return { state_changed = true }
      end
    end
    if dev.pm and report_devnum == dev.hidpp.devnum
        and sub == dev.hidpp.features[PROFILE_MANAGEMENT] and (event.report:byte(4) & 0x0f) == 0 then
      dev.pm.mode = pm.mode(dev)
      if dev.lighting then dev.lighting.host = dev.pm.mode.host end
      return { state_changed = true }
    end
    local active = lighting.user_activity_report(dev, event.report)
    if active == false then
      lighting.sleep_lighting(dev)
      return nil
    elseif active and dev.lighting.sleeping then
      if dev.lighting.last_state then callbacks.apply(dev, dev.lighting.last_state)
      else restore_rgb_control(dev) end
      return nil
    end
    for _, setting in ipairs(SETTINGS) do
      local input = setting.input and setting.input(dev, event.report)
      if input then return { button_events = input } end
    end
    local buttons = button_events(dev, event.report)
    if not buttons then return nil end
    return { button_events = buttons }
  end,
  set_dpi = set_sensor_dpi,
  set_dpi_steps = function(dev, steps)
    if #steps == 0 then error("DPI steps list cannot be empty") end
    if not dev.onboard or onboard_mode(dev) == 2 then
      dev.software_dpi_steps = { table.unpack(steps) }
      return
    end
    local state = refresh_onboard(dev)
    local sector = state.active_sector
    if sector == 0 then error("no active onboard profile") end
    if sector >= 0x0100 then error("active onboard profile is read-only") end
    local data = read_sector(dev, sector, state.sector_size)
    local patched = patch_sector_dpi(data, state.sector_size, steps)
    if patched:sub(1, -3) == data:sub(1, -3) then return end
    write_sector(dev, sector, patched)
    refresh_onboard(dev)
    restore_rgb_control(dev)
  end,
  dpi_status = function(dev)
    if not dev.available_dpis then return nil end
    local onboard = dev.onboard ~= nil and onboard_mode(dev) ~= 2
    local steps = onboard and dev.onboard.profile_steps or dev.software_dpi_steps
    if not steps or #steps == 0 then steps = dev.available_dpis end
    local current = dev.current_dpi
    return { min = dev.available_dpis[1] or current or 100,
      max = dev.available_dpis[#dev.available_dpis] or current or 25600,
      steps = steps, available_dpis = dev.available_dpis, onboard = onboard,
      mode_control = dev.onboard and "host_mode" or nil, current = current }
  end,
  read_status = function(dev)
    local status = { ranges = {}, choices = {} }
    if dev.report_rates then status.choices.report_rate = selected_report_rate(dev, dev.report_rates) end
    for _, setting in ipairs(SETTINGS) do
      if setting.status then setting.status(dev, status) end
    end
    if next(status.ranges) == nil then status.ranges = nil end
    if next(status.choices) == nil then status.choices = nil end
    return status
  end,
  key_remap_host_mode = function(dev)
    return not dev.onboard or dev.onboard.mode == 2
  end,
  onboard_profiles_status = function(dev)
    if not dev.pm then return onboard_status(dev) end
    local state = dev.pm
    state.mode = pm.mode(dev)
    local host = dev.lighting and dev.lighting.host
    if host == nil then host = state.mode.host end
    local active = not host and state.mode.active or 0
    local slots = {}
    for _, e in ipairs(state.user.entries) do
      if e.type == pm.PROFILE_TYPE then
        slots[#slots + 1] = { index = e.id, read_only = false, enabled = true,
          active = active == e.id, has_rom_default = pm.entry(state.factory, e.id, pm.PROFILE_TYPE) ~= nil }
      end
    end
    -- The file system has no enabled flag: every profile file is a slot.
    return { active_slot = active, slots = slots, slots_fixed = true }
  end,
  switch_profile = function(dev, slot)
    if dev.pm then
      local state = dev.pm
      state.mode = pm.mode(dev)
      if state.mode.host then error("device is in host mode; switch to onboard mode first") end
      activate_profile(dev, state, slot)
      -- Key presets belong to a profile; the device's mappings follow it.
      remap.rearm(dev)
      return
    end
    local state = refresh_onboard(dev)
    if state.mode == 2 then error("device is in host mode; switch to onboard mode first") end
    local enabled = false
    for _, entry in ipairs(state.directory) do
      if entry.sector == slot then enabled = entry.enabled; break end
    end
    if not enabled then error("profile slot is not enabled") end
    feature(dev, ONBOARD_PROFILES, 0x30, bytes((slot >> 8) & 0xff, slot & 0xff))
    refresh_onboard(dev)
  end,
  restore_profile = function(dev, slot)
    if dev.pm then
      local state = dev.pm
      pm.restore_profile(dev, state, slot)
      if pm.active_profile(state) == slot then
        activate_profile(dev, state, slot)
        remap.rearm(dev)
      end
      return
    end
    if slot >= 0x0100 then error("profile is read-only") end
    local state = refresh_onboard(dev)
    if slot > state.rom_count then error("profile has no factory default") end
    restore_profile(dev, slot)
    refresh_onboard(dev); restore_rgb_control(dev)
  end,
  set_profile_enabled = function(dev, slot, enabled)
    if dev.pm then error("the onboard profiles of this device cannot be disabled") end
    if slot >= 0x0100 then error("profile is read-only") end
    local state = refresh_onboard(dev)
    local found = false
    for _, entry in ipairs(state.directory) do
      if entry.sector == slot then
        if entry.enabled == enabled then return end
        found = true
        break
      end
    end
    if not found then error("profile slot not present in directory") end
    local values = { state.directory_data:byte(1, state.sector_size) }
    found = false
    for _, entry in ipairs(state.directory) do
      if entry.sector == slot then
        values[entry.offset + 2] = enabled and 1 or 0; found = true; break
      end
    end
    if not found then error("profile slot not present in directory") end
    local data = with_sector_crc(bytes(table.unpack(values)), state.sector_size)
    write_sector(dev, 0, data)
    refresh_onboard(dev); restore_rgb_control(dev)
  end,
  set_button_mapping = function(dev, mapping)
    set_remap_mapping(dev, mapping.cid, mapping.base, mapping.shifted)
  end,
  reset_button_mapping = function(dev, cid)
    set_remap_mapping(dev, cid, false, false)
  end,
  reset_all_button_mappings = function(dev)
    local remap = dev.remap
    if not remap then return end
    local cids = {}
    for cid in pairs(remap.base) do cids[cid] = true end
    for cid in pairs(remap.shifted) do cids[cid] = true end
    for cid in pairs(cids) do set_remap_mapping(dev, cid, false, false) end
  end,
  key_remap_layer = function(dev, active)
    remap.set_layer(dev, active)
  end,
  set_range = function(dev, key, value)
    local handler = setting_handler(dev, key)
    if handler then return handler(dev, value) end
    if key == "power_off_timer" then
      if not dev.power_off_timer then error("power-off timer unavailable") end
      feature(dev, ADC_MEASUREMENT, 0x20, bytes(math.max(1, math.min(60, math.floor(value)))))
    elseif key == "bass_tone" and dev.bass_tone then
      feature(dev, BASS_TONE, 0x10, bytes(math.max(0, math.min(100, math.floor(value + 0.5)))))
    elseif key == "sidetone" then
      feature(dev, SIDETONE, 0x10, bytes(math.max(0, math.min(100, value))))
    elseif key == "brightness" then
      local level = math.max(0, math.min(0xffff, value))
      -- Some firmware accepts only discrete levels (G560: 0/25/50/100).
      local levels = dev.profile and dev.profile.brightness_levels
      if levels then
        local best = levels[1]
        for _, candidate in ipairs(levels) do
          if math.abs(candidate - level) < math.abs(best - level) then best = candidate end
        end
        level = best
      end
      feature(dev, BRIGHTNESS_CONTROL, 0x20, bytes((level >> 8) & 0xff, level & 0xff))
    else
      error("unknown range control: " .. key)
    end
  end,
  set_boolean = function(dev, key, value)
    local handler = setting_handler(dev, key)
    if handler then return handler(dev, value) end
    if key == "host_mode" and dev.lighting and profile_managed(dev) then
      local last = dev.lighting.last_state
      if not value then lighting.release_rgb_control(dev)
      elseif last and not (last.mode == "native_effect" and last.id == "signature") then
        lighting.enter_host_mode(dev)
        callbacks.apply(dev, last)
      else restore_rgb_control(dev) end
    elseif key == "host_mode" then
      if not dev.onboard then error("ONBOARD_PROFILES unavailable") end
      set_onboard_mode(dev, value)
      if value then remap.rearm(dev)
      else dev.current_dpi = profile_dpi(dev.onboard) or dev.current_dpi end
    elseif key == "hires_invert" or key == "hires_resolution" or key == "hires_diversion" then
      local current = feature(dev, HIRES_WHEEL, 0x10):byte(1) or 0
      local mask = key == "hires_invert" and 0x04 or key == "hires_resolution" and 0x02 or 0x01
      local mode = value and (current | mask) or (current & (~mask))
      feature(dev, HIRES_WHEEL, 0x20, bytes(mode, 0))
      dev.hires.mode = mode
    elseif key == "brightness_on" then
      if not dev.brightness or not dev.brightness.has_on_off then error("brightness on/off unavailable") end
      feature(dev, BRIGHTNESS_CONTROL, 0x40, bytes(value and 1 or 0))
      dev.brightness.on = value
    else
      error("unknown boolean control: " .. key)
    end
  end,
  get_booleans = function(dev)
    local out = {}
    if dev.onboard then out[#out + 1] = { key = "host_mode", value = onboard_mode(dev) == 2 } end
    if dev.lighting and profile_managed(dev) then
      out[#out + 1] = { key = "host_mode", value = pm.mode(dev).host }
    end
    if dev.hires then
      local current = feature(dev, HIRES_WHEEL, 0x10):byte(1) or dev.hires.mode or 0
      dev.hires.mode = current
      if dev.hires.has_invert then out[#out + 1] = {
        key = "hires_invert", value = (current & 0x04) ~= 0 } end
      out[#out + 1] = { key = "hires_resolution", value = (current & 0x02) ~= 0 }
      out[#out + 1] = { key = "hires_diversion", value = (current & 0x01) ~= 0 }
    end
    if dev.brightness and dev.brightness.has_on_off then
      dev.brightness.on = ((feature(dev, BRIGHTNESS_CONTROL, 0x30):byte(1) or 0) & 1) ~= 0
      out[#out + 1] = { key = "brightness_on", value = dev.brightness.on }
    end
    for _, setting in ipairs(SETTINGS) do
      if setting.booleans then setting.booleans(dev, out) end
    end
    return out
  end,
  trigger_action = function(dev, key)
    local handler = setting_handler(dev, key)
    if not handler then error("unknown action control: " .. key) end
    handler(dev)
  end,
  set_choice = function(dev, key, selected)
    local handler = setting_handler(dev, key)
    if handler then return handler(dev, selected) end
    if key ~= "report_rate" then error("unknown choice control: " .. key) end
    local rates = assert(dev.report_rates, "REPORT_RATE unavailable")
    local option = assert(rates.options[selected + 1], "report-rate selection out of range")
    local was_host = not dev.onboard or onboard_mode(dev) == 2
    if dev.onboard and not was_host then set_onboard_mode(dev, true) end
    local ok, err = pcall(request, dev, dev.hidpp.devnum, rates.index,
      rates.ext and 0x30 or 0x20, bytes(option.wire))
    if dev.onboard and not was_host then set_onboard_mode(dev, false); restore_rgb_control(dev) end
    if not ok then error(err) end
    rates.current = option.wire
  end,
  get_equalizer = function(dev)
    return (dev.equalizer and dev.equalizer.result) or equalizer_read(dev) or error("EQUALIZER unavailable")
  end,
  set_eq_preset = function(dev, preset)
    local eq = dev.equalizer or equalizer_read(dev)
    if not eq then error("EQUALIZER unavailable") end
    local entry = eq.result.presets[preset + 1] or error("unknown EQ preset " .. tostring(preset))
    if entry.bands then write_eq_bands(dev, entry.bands) end
    eq.result.selected_preset = preset
  end,
  set_eq_bands = function(dev, values)
    write_eq_bands(dev, values)
    dev.equalizer.result.selected_preset = 0
  end,
  apply = function(dev, state)
    if dev.lighting then dev.lighting.last_state = state end
    if state.mode == "native_effect" then
      if dev.lighting and dev.lighting.native then
        local signature = dev.pm and state.id == "signature" and profile_signature(dev)
        if signature then
          -- The firmware plays its signature from the profile, so the host
          -- hands the LEDs back after writing it.
          local params = signature_params(state.params or {}, signature.params)
          profile_lighting(dev, {
            [1] = { id = signature.active, params = params },
            [3] = { id = signature.inactive, params = params },
          }, pm.FLAGS_SIGNATURE, false)
          if dev.lighting.host ~= false then lighting.release_rgb_control(dev) end
          return
        end
        if dev.pm and dev.lighting.host == false then
          local wire, params = lighting.native_record(dev, state.id, state.params or {})
          profile_lighting(dev, { [2] = { id = wire, params = params }, [4] = { id = wire, params = params } },
            pm.FLAGS_CUSTOM)
          return
        end
        -- Match the native driver: every explicit state apply reclaims LED
        -- control. Onboard mode, reconnects, and prior effects can make the
        -- firmware silently ignore otherwise-valid per-key packets. It is also
        -- the only acknowledged call here, so its failure must not be swallowed.
        restore_rgb_control(dev)
        if state.id == "signature" then
          set_signature(dev, (state.params or {}).brightness or 100)
          -- Hand the LEDs back so the firmware plays the profile lighting.
          feature(dev, RGB_EFFECTS, 0x50, bytes(1, 0, 0))
        else
          apply_native_effect(dev, state.id, state.params or {})
        end
      end
      return
    end
    if not dev.lighting then return end
    if state.mode == "static" and dev.pm and dev.lighting.host == false then
      local wire, params = lighting.static_record(state.color or { r = 0, g = 0, b = 0 })
      profile_lighting(dev, { [2] = { id = wire, params = params }, [4] = { id = wire, params = params } },
        pm.FLAGS_CUSTOM)
      return
    end
    restore_rgb_control(dev)
    if state.mode == "per_led" then
      if dev.lighting.wire == "per_key" then
        write_per_key_pairs(dev, state.channels)
      else
        for zone_id, led_colors in pairs(state.channels or {}) do
          local _, color = next(led_colors)
          if color then write_rgb_zone(dev, zone_id, { color }) end
        end
      end
      return
    end
    if state.mode ~= "static" then return end
    local color = state.color or { r = 0, g = 0, b = 0 }
    if dev.lighting.wire == "per_key" then
      local colors = {}; for _ = 1, #dev.lighting.led_ids do colors[#colors + 1] = color end
      write_per_key_frame(dev, colors)
    else
      for zone = 0, dev.lighting.channels - 1 do write_rgb_zone(dev, "zone_" .. zone, { color }) end
    end
  end,
  write_frame = function(dev, zone_id, bytes)
  local colors = {}
  for i = 1, #bytes, 3 do colors[#colors + 1] = { r = bytes[i] or 0, g = bytes[i + 1] or 0, b = bytes[i + 2] or 0 } end
    if dev.lighting and dev.lighting.sleeping then return end
    write_rgb_zone(dev, zone_id, colors)
  end,
  close = release_on_close,
  close_child = release_on_close,
}

return callbacks
end
