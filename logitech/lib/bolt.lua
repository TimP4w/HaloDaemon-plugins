-- SPDX-License-Identifier: GPL-2.0-or-later
-- Logi Bolt receiver: paired-slot records, unpairing, and discovery pairing
-- with a passkey.

return function(api)
  local DIRECT = 0xff
  local bytes = api.bytes
  local FLAGS, CONNECTIONS, DISCOVERY, PAIRING, INFO = 0x0000, 0x0002, 0x00c0, 0x02c1, 0xb5
  local SLOTS = 6
  local SESSION_MS = 90000
  local MAX_DISCOVERY_SECS = 60
  local FIRST_NAME_BYTES, SECOND_NAME_BYTES = 13, 14
  local KEYBOARD = 0x01
  local PAIRING_ERRORS = { [0x01] = "the device did not answer in time" }

  local function info(dev, sub_register, chunk)
    api.send(dev, api.packet(DIRECT, 0x83, INFO, bytes(sub_register, chunk or 0), false))
    return api.dispatch(dev, DIRECT, 0x83, INFO, function(reply)
      return reply:byte(5) == sub_register and (chunk == nil or reply:byte(6) == chunk)
    end)
  end

  local function codename(dev, slot)
    local ok, first = pcall(info, dev, 0x60 + slot, 0x01)
    if not ok then return nil end
    local length = first:byte(3) or 0
    local name = first:sub(4, 3 + math.min(length, FIRST_NAME_BYTES))
    if length > FIRST_NAME_BYTES then
      local more, second = pcall(info, dev, 0x60 + slot, 0x02)
      if more then name = name .. second:sub(3, 2 + math.min(length - FIRST_NAME_BYTES, SECOND_NAME_BYTES)) end
    end
    name = name:gsub("%z.*", "")
    return #name > 0 and name or nil
  end

  local function children(dev, branded, device_type)
    dev.slot_online = dev.slot_online or {}
    local out, by_unit = {}, {}
    for slot = 1, SLOTS do
      local ok, record = pcall(info, dev, 0x50 + slot)
      if ok then
        local flags = record:byte(2) or 0
        local wpid = (record:byte(3) or 0) | ((record:byte(4) or 0) << 8)
        local a, b, c, d = record:byte(5, 8)
        local unit = d and string.format("%02X%02X%02X%02X", a, b, c, d) or nil
        if unit == "00000000" then unit = nil end
        if dev.slot_online[slot] == nil then dev.slot_online[slot] = (flags & 0x40) == 0 end
        local child = {
          index = slot, key = tostring(slot), serial = unit,
          id = unit and ("logitech-" .. unit) or string.format("logitech_%04x_%d", wpid, slot),
          name = branded(codename(dev, slot)), device_type = device_type(flags & 0x0f),
          extra = { wpid = wpid, kind = flags & 0x0f },
        }
        local kept = unit and by_unit[unit]
        if not kept then
          out[#out + 1] = child
          if unit then by_unit[unit] = #out end
        elseif dev.slot_online[slot] and not dev.slot_online[out[kept].index] then
          out[kept] = child
        end
      end
    end
    return out
  end

  local function command(dev, reg, args)
    local ok, err = pcall(api.write, dev, DIRECT, reg, args, true)
    if ok then return end
    local code, receiver = api.hidpp_error(err)
    if receiver and code == 0x05 then error("no free pairing slot on the receiver", 0) end
    error(err, 0)
  end

  local function close_session(dev)
    local session = dev.bolt
    dev.bolt, dev.passkey = nil, nil
    if session.phase == "discovering" then
      pcall(api.write, dev, DIRECT, DISCOVERY, bytes(session.window, 0x02, 0), true)
    else
      pcall(api.write, dev, DIRECT, PAIRING, bytes(0x02), true)
    end
    pcall(api.write, dev, DIRECT, FLAGS, session.flags, true)
  end

  local function fail(dev, message)
    close_session(dev)
    dev.pairing_state, dev.pairing_error = "error", message
    return { state_changed = true }
  end

  local function start(dev, timeout_secs)
    if dev.bolt then close_session(dev) end
    local flags = api.read(dev, DIRECT, FLAGS):sub(1, 3)
    local f0, f1, f2 = flags:byte(1, 3)
    local window = math.max(1, math.min(MAX_DISCOVERY_SECS, timeout_secs))
    dev.bolt = { phase = "discovering", flags = flags, window = window,
      deadline = halod.monotonic_ms() + SESSION_MS, partial = {}, found = {}, candidates = {} }
    dev.pairing_state, dev.pairing_error, dev.passkey = "discovering", nil, nil
    local ok, err = pcall(function()
      command(dev, FLAGS, bytes(f0 or 0, (f1 or 0) | 0x09, f2 or 0))
      command(dev, DISCOVERY, bytes(window, 0x01, 0))
    end)
    if not ok then
      fail(dev, tostring(err))
      error(err, 0)
    end
  end

  local function stop(dev)
    if dev.bolt then close_session(dev) end
    dev.pairing_state, dev.pairing_error, dev.passkey = "idle", nil, nil
  end

  local function pick(dev, id)
    local session = dev.bolt
    if not session or session.phase ~= "discovering" then error("no device discovery is running", 0) end
    local candidate = session.found[id] or error("unknown pairing candidate " .. tostring(id), 0)
    session.phase, session.chosen = "pairing", candidate
    local ok, err = pcall(command, dev, PAIRING, bytes(0x01, 0x00) .. candidate.address
      .. bytes(candidate.authentication, candidate.kind == KEYBOARD and 20 or 10))
    if not ok then
      fail(dev, tostring(err))
      error(err, 0)
    end
  end

  local function expire(dev)
    if not dev.bolt or halod.monotonic_ms() < dev.bolt.deadline then return nil end
    return fail(dev, "pairing timed out")
  end

  local function hex(data)
    return (data:gsub(".", function(c) return string.format("%02x", c:byte()) end))
  end

  local function clicks(value)
    local out = {}
    for bit = 9, 0, -1 do out[#out + 1] = ((value >> bit) & 1) == 1 and "right" or "left" end
    return out
  end

  local function discovered(dev, session, report, p, branded, device_type)
    local counter = p(0) | (p(1) << 8)
    local part = session.partial[counter] or {}
    if p(2) == 0 then
      part.kind, part.authentication, part.address = p(4) & 0x0f, p(15), report:sub(11, 16)
    elseif p(2) == 1 then
      part.name = report:sub(8, 7 + p(3))
    else
      return nil
    end
    session.partial[counter] = part
    if not part.address or #part.address ~= 6 or not part.name then return nil end
    session.partial[counter] = nil
    local id = hex(part.address)
    if session.found[id] then return nil end
    session.found[id] = part
    session.candidates[#session.candidates + 1] = { id = id,
      name = branded(#part.name > 0 and part.name or nil), kind = device_type(part.kind) }
    return { state_changed = true }
  end

  local function event(dev, report, branded, device_type)
    local session = dev.bolt
    if not session or report:byte(2) ~= DIRECT then return nil end
    local sub = report:byte(3)
    local function p(k) return report:byte(4 + k) or 0 end
    if sub == 0x4f and session.phase == "discovering" then
      return discovered(dev, session, report, p, branded, device_type)
    elseif sub == 0x4d and session.phase ~= "discovering" then
      local digits = report:sub(5, 10):gsub("%z.*", "")
      if digits == "" or digits:find("%D") then return fail(dev, "the receiver sent a malformed passkey") end
      session.phase = "passkey"
      dev.pairing_state = "passkey"
      dev.passkey = (session.chosen.authentication & 0x01) ~= 0 and { digits = digits }
        or { clicks = clicks(tonumber(digits)) }
      return { state_changed = true }
    elseif (sub == 0x53 or sub == 0x54) and p(1) ~= 0 then
      return fail(dev, PAIRING_ERRORS[p(1)] or string.format("pairing failed (0x%02x)", p(1)))
    elseif sub == 0x54 and p(0) == 0x02 then
      dev.bolt, dev.passkey = nil, nil
      pcall(api.write, dev, DIRECT, FLAGS, session.flags, true)
      dev.pairing_state, dev.pairing_error = "paired", nil
      pcall(api.write, dev, DIRECT, CONNECTIONS, bytes(0x02))
      return { state_changed = true, children_changed = true }
    end
    return nil
  end

  local function status(dev, out)
    local session = dev.bolt
    if session and session.phase == "discovering" and #session.candidates > 0 then
      out.candidates = session.candidates
    end
    if dev.pairing_state == "passkey" then out.passkey = dev.passkey end
    return out
  end

  local function unpair(dev, slot)
    command(dev, PAIRING, bytes(0x03, slot))
  end

  return { children = children, start = start, stop = stop, pick = pick, expire = expire,
    event = event, status = status, unpair = unpair }
end
