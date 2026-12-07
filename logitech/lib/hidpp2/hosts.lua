-- SPDX-License-Identifier: GPL-2.0-or-later

return function(api)
local bytes, feature, notify, unknown_value = api.bytes, api.feature, api.notify, api.unknown_value
local unreachable = api.unreachable

local CHANGE_HOST, HOSTS_INFO = 0x1814, 0x1815
local NAME_CHUNK = 14

local function has(dev, code) return dev.hidpp.features[code] ~= nil end

local function read_name(dev, host, length)
  local parts = {}
  for offset = 0, length - 1, NAME_CHUNK do
    local reply = feature(dev, HOSTS_INFO, 0x30, bytes(host, offset))
    if reply:byte(1) ~= host or reply:byte(2) ~= offset then error("host name reply for another slot") end
    parts[#parts + 1] = reply:sub(3, 2 + NAME_CHUNK)
  end
  local name = table.concat(parts):sub(1, length):match("^[^\0]*")
  return name ~= "" and name or nil
end

local function optional_name(dev, host, length)
  local ok, name = pcall(read_name, dev, host, length)
  if ok then return name end
  if unreachable(name) then error(name, 0) end
end

local function slot(dev, host, can_name)
  local info = feature(dev, HOSTS_INFO, 0x10, bytes(host))
  local status, length = info:byte(2) or 0, info:byte(5) or 0
  if status > 1 then unknown_value(dev, "host slot status", status) end
  local name = can_name and length > 0 and optional_name(dev, host, length) or nil
  return { empty = status == 0 and length == 0, name = name }
end

local easy_switch = {
  probe = function(dev, declare, handle)
    if not has(dev, CHANGE_HOST) then return end
    local info = feature(dev, CHANGE_HOST, 0x00)
    local count, current = info:byte(1) or 0, info:byte(2) or 0
    if count == 0 then return end
    local can_name = has(dev, HOSTS_INFO) and ((feature(dev, HOSTS_INFO, 0x00):byte(1) or 0) & 0x01) ~= 0
    local options, empty = {}, {}
    for host = 0, count - 1 do
      local label = "Host " .. (host + 1)
      if has(dev, HOSTS_INFO) then
        local s = slot(dev, host, can_name)
        empty[host] = s.empty
        if s.name then label = label .. ": " .. s.name elseif s.empty then label = label .. " (empty)" end
      end
      options[#options + 1] = { id = tostring(host), label = label }
    end
    if current >= count then
      unknown_value(dev, "current host", current)
      current = 0
    end
    dev.easy_switch = { count = count, current = current, empty = empty }
    declare("choices", { key = "easy_switch_host", label = "Easy-Switch Host", options = options,
      default = current, category = "Connection" }, current)
    handle("easy_switch_host", function(d, host)
      local state = d.easy_switch
      if host < 0 or host >= state.count then error("no such host", 0) end
      if state.empty[host] then error("host slot " .. (host + 1) .. " has no paired computer", 0) end
      if host == state.current then return end
      notify(d, CHANGE_HOST, 0x10, bytes(host))
      state.current = host
    end)
  end,
  status = function(dev, status)
    if dev.easy_switch then status.choices.easy_switch_host = dev.easy_switch.current end
  end,
}

return { settings = { easy_switch } }
end
