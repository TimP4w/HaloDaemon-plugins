-- SPDX-License-Identifier: GPL-2.0-or-later

return function(api)
local bytes, feature, unknown_value, confirm = api.bytes, api.feature, api.unknown_value, api.confirm

local LONG = 0x11
local HOSTS_INFO = 0x1815
local BACKLIGHT = 0x1982
local LOCK_KEY_STATE = 0x4220
local FN_LEGACY, FN_DEFAULT_STATE, FN_MULTI_HOST = 0x40a0, 0x40a2, 0x40a3
local DISABLE_KEYS = 0x4521
local DUAL_PLATFORM, MULTI_PLATFORM = 0x4530, 0x4531

local function has(dev, code) return dev.hidpp.features[code] ~= nil end

local function set(value, mask) return (value & mask) ~= 0 end

local function clamp(value, min, max) return math.max(min, math.min(max, value)) end

local function function_id(report) return report:byte(4) >> 4 end

local function fn_state(dev, raw)
  raw = raw or 0
  if raw > 1 then unknown_value(dev, "Fn inversion state", raw) end
  return raw == 1
end

local FN_VARIANTS = {}
FN_VARIANTS[FN_MULTI_HOST] = {
  read = function(dev) return (feature(dev, FN_MULTI_HOST, 0x00, bytes(0xff)):byte(2) or 0) ~= 0 end,
  write = function(dev, value)
    local host = has(dev, HOSTS_INFO) and feature(dev, HOSTS_INFO, 0x00):byte(4) or 0xff
    return (feature(dev, FN_MULTI_HOST, 0x10, bytes(host, value and 1 or 0)):byte(2) or 0) ~= 0
  end,
  announced = function(report) return report:byte(1) == LONG end,
}
FN_VARIANTS[FN_DEFAULT_STATE] = {
  read = function(dev) return fn_state(dev, feature(dev, FN_DEFAULT_STATE, 0x00):byte(1)) end,
  write = function(dev, value)
    return fn_state(dev, feature(dev, FN_DEFAULT_STATE, 0x10, bytes(value and 1 or 0)):byte(1))
  end,
  announced = function(report) return function_id(report) == 1 end,
}
FN_VARIANTS[FN_LEGACY] = {
  read = function(dev) return fn_state(dev, (feature(dev, FN_LEGACY, 0x00):byte(1) or 0) & 0x0f) end,
  write = function(dev, value)
    feature(dev, FN_LEGACY, 0x10, bytes(value and 1 or 0))
    return FN_VARIANTS[FN_LEGACY].read(dev)
  end,
}

local function fn_reread(code)
  return function(dev)
    local state = dev.fn_inversion
    if not state or state.code ~= code then return false end
    state.value = FN_VARIANTS[code].read(dev)
    return true
  end
end

local fn_inversion = {
  probe = function(dev, declare, handle)
    for _, code in ipairs({ FN_MULTI_HOST, FN_DEFAULT_STATE, FN_LEGACY }) do
      if has(dev, code) then
        dev.fn_inversion = { code = code, value = FN_VARIANTS[code].read(dev) }
        declare("booleans", { key = "fn_inversion", label = "Swap Fx Function", category = "Keyboard" })
        handle("fn_inversion", function(d, value)
          local state = d.fn_inversion
          state.value = FN_VARIANTS[state.code].write(d, value)
          confirm("Fn inversion", value, nil, state.value)
        end)
        return
      end
    end
  end,
  booleans = function(dev, out)
    local state = dev.fn_inversion
    if not state then return end
    local ok, value = pcall(FN_VARIANTS[state.code].read, dev)
    if ok then state.value = value end
    out[#out + 1] = { key = "fn_inversion", value = state.value }
  end,
  broadcasts = {
    [FN_MULTI_HOST] = { announced = FN_VARIANTS[FN_MULTI_HOST].announced, reread = fn_reread(FN_MULTI_HOST) },
    [FN_DEFAULT_STATE] = { announced = FN_VARIANTS[FN_DEFAULT_STATE].announced, reread = fn_reread(FN_DEFAULT_STATE) },
  },
}

local DISABLEABLE_KEYS = {
  { mask = 0x01, key = "disable_caps_lock", label = "Disable Caps Lock" },
  { mask = 0x02, key = "disable_num_lock", label = "Disable Num Lock" },
  { mask = 0x04, key = "disable_scroll_lock", label = "Disable Scroll Lock" },
  { mask = 0x08, key = "disable_insert", label = "Disable Insert" },
  { mask = 0x10, key = "disable_windows_key", label = "Disable Windows Key" },
}

local function read_disabled_keys(dev)
  dev.disable_keys.mask = feature(dev, DISABLE_KEYS, 0x10):byte(1) or 0
end

local disable_keys = {
  probe = function(dev, declare, handle)
    if not has(dev, DISABLE_KEYS) then return end
    local caps = feature(dev, DISABLE_KEYS, 0x00):byte(1) or 0
    if (caps & ~0x1f) ~= 0 then unknown_value(dev, "disableable keys", caps) end
    if (caps & 0x1f) == 0 then return end
    dev.disable_keys = { caps = caps }
    read_disabled_keys(dev)
    for _, entry in ipairs(DISABLEABLE_KEYS) do
      if set(caps, entry.mask) then
        declare("booleans", { key = entry.key, label = entry.label, category = "Keyboard" })
        handle(entry.key, function(d, value)
          local mask = d.disable_keys.mask
          feature(d, DISABLE_KEYS, 0x20, bytes(value and (mask | entry.mask) or (mask & ~entry.mask)))
          read_disabled_keys(d)
          confirm(entry.label, value, nil, set(d.disable_keys.mask, entry.mask))
        end)
      end
    end
  end,
  booleans = function(dev, out)
    local state = dev.disable_keys
    if not state then return end
    for _, entry in ipairs(DISABLEABLE_KEYS) do
      if set(state.caps, entry.mask) then out[#out + 1] = { key = entry.key, value = set(state.mask, entry.mask) } end
    end
  end,
  broadcasts = {
    [DISABLE_KEYS] = {
      announced = function(report) return function_id(report) == 2 end,
      reread = function(dev)
        if not dev.disable_keys then return false end
        read_disabled_keys(dev)
        return true
      end,
    },
  },
}

local OS_NAMES = {
  { 0x0100, "Windows" }, { 0x0200, "Windows Embedded" }, { 0x0400, "Linux" }, { 0x0800, "ChromeOS" },
  { 0x1000, "Android" }, { 0x2000, "macOS" }, { 0x4000, "iOS" }, { 0x8000, "webOS" }, { 0x0001, "Tizen" },
}
local DUAL_PLATFORMS = { { id = "0", label = "iOS / macOS" }, { id = "1", label = "Android / Windows" } }
local NO_PLATFORM = 0xff

local function platform_label(mask, index)
  local names = {}
  for _, entry in ipairs(OS_NAMES) do
    if set(mask or 0, entry[1]) then names[#names + 1] = entry[2] end
  end
  return #names > 0 and table.concat(names, " / ") or ("Platform " .. (index + 1))
end

local function read_platform(dev)
  local state = dev.platform
  if state.code == MULTI_PLATFORM then
    local info = feature(dev, MULTI_PLATFORM, 0x00)
    state.host, state.current = info:byte(6) or 0, info:byte(7) or NO_PLATFORM
  else
    state.current = feature(dev, DUAL_PLATFORM, 0x00):byte(1) or 0
  end
end

local function selected_platform(dev)
  local state = dev.platform
  if state.current == NO_PLATFORM then return 0 end
  if state.current >= #state.options then
    unknown_value(dev, "platform", state.current)
    return 0
  end
  return state.current
end

local function write_platform(dev, selected)
  local state = dev.platform
  if not state.settable then error("the platform cannot be set by software", 0) end
  if not state.options[selected + 1] then error("platform selection out of range", 0) end
  local before = state.current
  if state.code == MULTI_PLATFORM then
    feature(dev, MULTI_PLATFORM, 0x30, bytes(state.host, selected))
    state.current = feature(dev, MULTI_PLATFORM, 0x20, bytes(state.host)):byte(3) or NO_PLATFORM
  else
    feature(dev, DUAL_PLATFORM, 0x20, bytes(selected))
    read_platform(dev)
  end
  confirm("platform", selected, before, state.current)
end

local function multi_platform_state(dev)
  local info = feature(dev, MULTI_PLATFORM, 0x00)
  local caps = ((info:byte(1) or 0) << 8) | (info:byte(2) or 0)
  local platforms, descriptors, hosts = info:byte(3) or 0, info:byte(4) or 0, info:byte(5) or 0
  local host = info:byte(6) or 0
  if platforms == 0 then return nil end
  local masks = {}
  for descriptor = 0, descriptors - 1 do
    local reply = feature(dev, MULTI_PLATFORM, 0x10, bytes(descriptor))
    local platform = reply:byte(1) or NO_PLATFORM
    if platform < platforms then
      masks[platform] = (masks[platform] or 0) | (((reply:byte(3) or 0) << 8) | (reply:byte(4) or 0))
    else
      unknown_value(dev, "platform descriptor platform", platform)
    end
  end
  local options = {}
  for platform = 0, platforms - 1 do
    options[#options + 1] = { id = tostring(platform), label = platform_label(masks[platform], platform) }
  end
  return { code = MULTI_PLATFORM, options = options, host = host, current = info:byte(7) or NO_PLATFORM,
    settable = (caps & 0x0200) ~= 0 and host < hosts }
end

local function platform_reread(code)
  return function(dev)
    if not dev.platform or dev.platform.code ~= code then return false end
    read_platform(dev)
    return true
  end
end

local platform = {
  probe = function(dev, declare, handle)
    local state
    if has(dev, MULTI_PLATFORM) then
      state = multi_platform_state(dev)
    elseif has(dev, DUAL_PLATFORM) then
      state = { code = DUAL_PLATFORM, options = DUAL_PLATFORMS, settable = true }
    end
    if not state then return end
    dev.platform = state
    if state.code == DUAL_PLATFORM then read_platform(dev) end
    local selected = selected_platform(dev)
    declare("choices", { key = "platform", label = "OS Layout", options = state.options, default = selected,
      category = "Keyboard" }, selected)
    handle("platform", write_platform)
  end,
  status = function(dev, status)
    if dev.platform then status.choices.platform = selected_platform(dev) end
  end,
  broadcasts = {
    [MULTI_PLATFORM] = { announced = function() return true end, reread = platform_reread(MULTI_PLATFORM) },
    [DUAL_PLATFORM] = {
      announced = function(report) return function_id(report) == 0 end,
      reread = platform_reread(DUAL_PLATFORM),
    },
  },
}

local LOCK_KEYS = {
  { mask = 0x01, key = "num_lock", label = "Num Lock" },
  { mask = 0x02, key = "caps_lock", label = "Caps Lock" },
  { mask = 0x04, key = "scroll_lock", label = "Scroll Lock" },
}

local function read_lock_keys(dev)
  local mask = feature(dev, LOCK_KEY_STATE, 0x00):byte(1) or 0
  if (mask & ~0x07) ~= 0 then unknown_value(dev, "lock key state", mask) end
  dev.lock_keys = mask
end

local lock_keys = {
  probe = function(dev, declare)
    if not has(dev, LOCK_KEY_STATE) then return end
    read_lock_keys(dev)
    for _, entry in ipairs(LOCK_KEYS) do
      declare("booleans", { key = entry.key, label = entry.label, category = "Keyboard", read_only = true })
    end
  end,
  booleans = function(dev, out)
    if not dev.lock_keys then return end
    for _, entry in ipairs(LOCK_KEYS) do out[#out + 1] = { key = entry.key, value = set(dev.lock_keys, entry.mask) } end
  end,
  broadcasts = {
    [LOCK_KEY_STATE] = {
      announced = function() return true end,
      reread = function(dev)
        if not dev.lock_keys then return false end
        read_lock_keys(dev)
        return true
      end,
    },
  },
}

local BACKLIGHT_AUTO, BACKLIGHT_TEMPORARY, BACKLIGHT_MANUAL = 1, 2, 3
local MODE_BITS = 0x18
local POWER_SAVE = 0x04
local POWER_SAVE_SUPPORTED, AUTO_SUPPORTED, MANUAL_SUPPORTED = 0x0400, 0x0800, 0x2000
local DURATION_UNIT, MAX_DURATION_UNITS = 5, 0x05a0

local function le16(reply, i) return (reply:byte(i) or 0) | ((reply:byte(i + 1) or 0) << 8) end

local function read_backlight(dev)
  local state = dev.backlight
  local reply = feature(dev, BACKLIGHT, 0x00)
  local options = le16(reply, 2)
  state.config = { enabled = set(reply:byte(1) or 0, 0x01), options = options, mode = (options & MODE_BITS) >> 3,
    level = reply:byte(6) or 0, hands_out = le16(reply, 7), hands_in = le16(reply, 9), powered = le16(reply, 11),
    not_powered = le16(reply, 13) }
  local info = feature(dev, BACKLIGHT, 0x20)
  local status = info:byte(3) or 0
  if status > 5 then unknown_value(dev, "backlight status", status) end
  state.levels, state.level = info:byte(1) or 0, info:byte(2) or 0
end

local function write_backlight(dev, change)
  read_backlight(dev)
  local config = dev.backlight.config
  local request = { enabled = config.enabled, options = config.options, level = config.level,
    mode = config.mode == BACKLIGHT_TEMPORARY and BACKLIGHT_AUTO or config.mode,
    hands_out = config.hands_out, hands_in = config.hands_in }
  change(request, dev.backlight)
  local options = ((request.options & 0xff) & ~MODE_BITS) | (request.mode << 3)
  feature(dev, BACKLIGHT, 0x10, bytes(request.enabled and 1 or 0, options, 0xff, request.level,
    request.hands_out & 0xff, request.hands_out >> 8, request.hands_in & 0xff, request.hands_in >> 8,
    config.powered & 0xff, config.powered >> 8, config.not_powered & 0xff, config.not_powered >> 8))
  read_backlight(dev)
  return config, dev.backlight.config
end

local function backlight_seconds(config)
  return clamp(config.hands_out * DURATION_UNIT, DURATION_UNIT, MAX_DURATION_UNITS * DURATION_UNIT)
end

local function backlight_auto(config)
  return config.mode == BACKLIGHT_AUTO or config.mode == BACKLIGHT_TEMPORARY
end

local backlight = {
  probe = function(dev, declare, handle)
    if not has(dev, BACKLIGHT) then return end
    local versioned = api.version_at_least(dev, BACKLIGHT, 3)
    dev.backlight = {}
    read_backlight(dev)
    local state, config = dev.backlight, dev.backlight.config
    local manual = set(config.options, MANUAL_SUPPORTED)
    state.auto_control = manual and set(config.options, AUTO_SUPPORTED)
    state.level_control = manual and versioned and state.levels > 1
    state.power_save_control = set(config.options, POWER_SAVE_SUPPORTED)
    state.timeout_control = versioned
    declare("booleans", { key = "backlight", label = "Backlight", category = "Backlight" })
    handle("backlight", function(d, value)
      local _, after = write_backlight(d, function(request) request.enabled = value end)
      confirm("backlight state", value, nil, after.enabled)
    end)
    if state.auto_control then
      declare("booleans", { key = "backlight_auto", label = "Automatic Backlight", category = "Backlight" })
      handle("backlight_auto", function(d, value)
        local _, after = write_backlight(d, function(request, s)
          request.mode = value and BACKLIGHT_AUTO or BACKLIGHT_MANUAL
          if not value and s.level_control then request.level = s.level end
        end)
        confirm("backlight mode", value, nil, backlight_auto(after))
      end)
    end
    if state.level_control then
      declare("ranges", { key = "backlight_level", label = "Backlight Level", min = 0, max = state.levels - 1,
        step = 1, default = clamp(state.level, 0, state.levels - 1), category = "Backlight" },
        clamp(state.level, 0, state.levels - 1))
      handle("backlight_level", function(d, value)
        local level = clamp(math.floor(value + 0.5), 0, d.backlight.levels - 1)
        local before, after = write_backlight(d, function(request)
          request.mode, request.level = BACKLIGHT_MANUAL, level
        end)
        confirm("backlight mode", BACKLIGHT_MANUAL, before.mode, after.mode)
        confirm("backlight level", level, before.level, after.level)
      end)
    end
    if state.power_save_control then
      declare("booleans", { key = "backlight_power_save", label = "Backlight Power Saving", category = "Backlight" })
      handle("backlight_power_save", function(d, value)
        local _, after = write_backlight(d, function(request)
          request.options = value and (request.options | POWER_SAVE) or (request.options & ~POWER_SAVE)
        end)
        confirm("backlight power saving", value, nil, set(after.options, POWER_SAVE))
      end)
    end
    if state.timeout_control then
      local seconds = backlight_seconds(config)
      declare("ranges", { key = "backlight_timeout", label = "Backlight Timeout (s)", min = DURATION_UNIT,
        max = MAX_DURATION_UNITS * DURATION_UNIT, step = DURATION_UNIT, default = seconds,
        category = "Backlight" }, seconds)
      handle("backlight_timeout", function(d, value)
        local units = clamp(math.floor(value / DURATION_UNIT + 0.5), 1, MAX_DURATION_UNITS)
        local before, after = write_backlight(d, function(request)
          request.hands_out, request.hands_in = units, units
        end)
        confirm("backlight timeout", units, before.hands_out, after.hands_out)
        confirm("backlight timeout", units, before.hands_in, after.hands_in)
      end)
    end
  end,
  booleans = function(dev, out)
    local state = dev.backlight
    if not state then return end
    out[#out + 1] = { key = "backlight", value = state.config.enabled }
    if state.auto_control then out[#out + 1] = { key = "backlight_auto", value = backlight_auto(state.config) } end
    if state.power_save_control then
      out[#out + 1] = { key = "backlight_power_save", value = set(state.config.options, POWER_SAVE) }
    end
  end,
  status = function(dev, status)
    local state = dev.backlight
    if not state then return end
    if state.level_control then status.ranges.backlight_level = clamp(state.level, 0, state.levels - 1) end
    if state.timeout_control then status.ranges.backlight_timeout = backlight_seconds(state.config) end
  end,
  broadcasts = {
    [BACKLIGHT] = {
      announced = function(report) return function_id(report) == 0 end,
      reread = function(dev)
        if not dev.backlight then return false end
        read_backlight(dev)
        return true
      end,
    },
  },
}

return { settings = { fn_inversion, disable_keys, platform, lock_keys, backlight } }
end
