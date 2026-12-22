-- A direct device that has answered once waits 20 empty read windows for a
-- reply, one still being probed waits 4; GAP and PROBE_GAP stand for a request
-- left unanswered that long.
local function gap(windows) return { gap = windows } end
local GAP, PROBE_GAP = gap(20), gap(4)

local function quiet(reads, empty)
  local out = {}
  for _, r in ipairs(reads) do
    if type(r) == "table" and r.gap then
      for _ = 1, r.gap do out[#out + 1] = empty or {} end
    else
      out[#out + 1] = r
    end
  end
  return out
end

local function report(report_id, devnum, sub, address, data)
  local out = { report_id, devnum, sub, address }
  for _, b in ipairs(data or {}) do out[#out + 1] = b end
  while #out < (report_id == 0x10 and 7 or 20) do out[#out + 1] = 0 end
  return out
end

local function wire_frame(report_id, devnum, sub, address, data)
  return string.char(table.unpack(report(report_id, devnum, sub, address, data)))
end

local function direct_frame(index, address, data) return wire_frame(0x11, 0xff, index, address, data) end

local function chars(text) return { text:byte(1, -1) } end

local function joined(...)
  local out = {}
  for _, list in ipairs({ ... }) do
    for _, item in ipairs(list) do out[#out + 1] = item end
  end
  return out
end

local function feature_table(devnum, fs, codes, versions)
  local out = { wire_frame(0x11, devnum, fs, 0x0a, { #codes }) }
  for _, code in ipairs(codes) do
    out[#out + 1] = wire_frame(0x11, devnum, fs, 0x1a, { code >> 8, code & 0xff, 0, (versions or {})[code] or 0 })
  end
  return out
end

local function fake_transport(replies, refused)
  local transport = { written = {}, deferred = {}, replies = replies or {}, reads = 0 }
  function transport.write(self, data)
    if refused and refused[data:byte(1)] then error("HID write error: report id refused") end
    self.written[#self.written + 1] = { data:byte(1, -1) }
  end
  function transport.has_companion() return false end
  function transport.read_any(self, size)
    self.reads = self.reads + 1
    return (table.remove(self.replies, 1) or ""):sub(1, size)
  end
  function transport.defer_event(self, frame) self.deferred[#self.deferred + 1] = frame end
  return transport
end

local function sent(transport, report_id, sub, address)
  local count = 0
  for _, w in ipairs(transport.written) do
    if (report_id == nil or w[1] == report_id) and w[3] == sub and (address == nil or w[4] == address) then
      count = count + 1
    end
  end
  return count
end

local function plugin() return halod.require("lib.hidpp2")(halod.require("lib.hidpp1")) end

local function bytes_of(r) return type(r) == "table" and string.char(table.unpack(r)) or r end

-- The harness drops empty scripted reads under event_report_ids, so silent windows run on the fake transport.
local function silent_windows(options)
  local callbacks = plugin()
  local replies = {}
  for _, r in ipairs(quiet(options.reads, "")) do replies[#replies + 1] = bytes_of(r) end
  local dev = { match = { vid = 0x046d, pid = options.pid or 0xc095, usage_page = 0xff00, usage = 1,
    key = options.key, vendor_wide = false }, transport = fake_transport(replies) }
  local handle = { dev = dev }
  function handle.initialize()
    local original_log = log
    log = function() end
    local result = callbacks.initialize(dev)
    log = original_log
    return result.ok ~= false and result
  end
  function handle.writes()
    local out = {}
    for _, w in ipairs(dev.transport.written) do out[#out + 1] = { data = w } end
    return out
  end
  function handle.clear() dev.transport.written = {} end
  function handle.queue_read(_, r) dev.transport.replies[#dev.transport.replies + 1] = bytes_of(r) end
  return setmetatable(handle, { __index = function(_, name)
    return function(_, ...) return callbacks[name](dev, ...) end
  end })
end

local function hid_event(callbacks, dev, frame) return callbacks.event(dev, { transport = "hid", report = frame }) end

local function profile_management_tests(h)
  -- PROFILE_MANAGEMENT codecs against the live G915 X flash.
  local PM = halod.require("lib.hidpp2.profile_mgmt")({ bytes = string.char,
    feature = function() error("codec only") end, feature_id = 0x8101 })
  local FKC = halod.require("lib.hidpp2.fkc")({ bytes = string.char,
    feature = function() error("codec only") end, request = function() error("codec only") end,
    feature_id = 0x1b05, control_list = 0x1b10 })
  local function unhex(text)
    return (text:gsub("%s+", ""):gsub("..", function(x) return string.char(tonumber(x, 16)) end))
  end
  h:assert_eq(PM.crc32("123456789"), 0xcbf43926, "profile files are checked with CRC-32")
  local live_dir = unhex([[b8 38 06 b2 03 01 81 01 40 63 31 dc 31 09 08 02 81 01 40 63 f5 02 35 0e 09
    03 81 01 40 63 00 67 34 cc 0a ff]])
  local parsed_dir = PM.parse_directory(live_dir)
  h:assert_eq(#parsed_dir.entries, 3, "the directory lists one entry per profile")
  h:assert_eq(parsed_dir.entries[3], { id = 3, type = 0x8101, flags = 0x40, length = 99,
    crc = 0x006734cc, location = 0x0a }, "directory entries decode")
  h:assert_eq(PM.serialize_directory(parsed_dir), live_dir, "the directory round-trips with its checksum")
  local live_profile = unhex([[
    01 01 00 3c 01 2c ff ff ff ff ff ff ff ff ff ff ff ff ff ff ff ff ff ff ff ff ff ff ff ff 18 ff
    00 81 80 aa ff 00 00 64 00 00 00 00 00 00 00 00 00 00 00 00 19 ff 00 81 80 aa ff 00 00 64 00 00
    00 00 00 00 00 00 00 00 00 00 03 00 00 00 00 00 00 00 00 00 00 00 00 44 00 18 08 ff ff ff ff ff
    ff ff ff]])
  h:assert_eq(PM.crc32(live_profile), 0x31dc3109, "a profile's directory checksum is its CRC-32")
  local prof = PM.parse_profile(live_profile, 4)
  h:assert_eq({ prof.id, prof.idle, prof.sleep, prof.flags }, { 1, 60, 300, 3 }, "profile header decodes")
  h:assert_eq(prof.leds[1].id, 0x18, "LED record 0 holds the firmware signature")
  h:assert_eq(prof.leds[3].id, 0x19, "LED record 2 holds the power-saving signature")
  h:assert_eq(prof.refs, { false, false, false, false }, "unused file references decode as absent")
  h:assert_eq(PM.serialize_profile(prof), live_profile, "a profile round-trips")
  prof.refs[1] = 4
  h:assert_eq({ PM.serialize_profile(prof):byte(92, 93) }, { 0, 4 }, "a file reference is a big-endian id")
  h:assert_eq(PM.allocate(parsed_dir, 13), 1, "new files take the first free sector")
  h:assert_eq(PM.allocate({ entries = { { length = 200, location = 1 } } }, 13), 3, "a long file spans sectors")
  local preset_groups = FKC.decode_preset(FKC.encode_preset({
    { cidx = 5, rows = { { opcode = 0x8002, action = 0x02, params = 0x04 }, { opcode = 0x8000 } } } }))
  h:assert_eq(preset_groups[1].cidx, 5, "preset groups name the control-list index")
  h:assert_eq(preset_groups[1].rows[1], { index = 0, flags = 0, action = 2, opcode = 0x8002, params = 4 },
    "preset rows round-trip")
  h:assert_eq(preset_groups[1].rows[2].index, 1, "rows are numbered across the file")
  h:assert_eq(FKC.disable_preset({ 7, 2 }), unhex("00 02 02 01 00 00 00 80 00 80 00 00 00 07 01 01 00 00 80 00 80 00 00 00"),
    "taken-over keys become sorted big-endian disabled rows")
  h:assert_eq(FKC.native_row({ type = "mouse_button", btn = "right" }),
    { flags = 0x80, opcode = 0x8001, params = 0x0002 }, "a mouse button runs in the firmware as a button mask")
  h:assert_eq(FKC.native_row({ type = "media_key", key = "volume_up" }),
    { flags = 0x80, opcode = 0x8003, params = 0xe9 }, "a media key runs in the firmware as a consumer usage")
  h:assert_eq(FKC.native_row({ type = "key_chord", key = 30, modifiers = {} }), nil, "other actions stay on the host")
  local mixed, mixed_rows = FKC.preset({ [3] = FKC.native_row({ type = "mouse_button", btn = "right" }), [1] = true })
  h:assert_eq(mixed, unhex("00 02 01 01 00 00 00 80 00 80 00 00 00 03 01 01 80 00 00 00 80 01 00 02"),
    "a preset mixes firmware actions with disabled rows")
  h:assert_eq(mixed_rows, { [0] = 1, [1] = 3 }, "row indexes map back to control-list indexes")
  local tags = {}
  for _, tag in ipairs(PM.LAYOUT_TAGS) do tags[#tags + 1] = { tag = tag } end
  tags[#tags + 1] = { tag = 0xe0, feature = 0x4523 }
  tags[#tags + 1] = { tag = 0xe1, feature = 0x1b05 }
  h:assert(PM.layout_known(tags), "the tag list the parser lays out is recognised")
  h:assert(not PM.layout_known({ table.unpack(tags, 2) }), "a profile layout with other tags is not edited")
  h:assert_eq(PM.ref_index({ refs = PM.file_refs(tags) }, 0x1b05), 2, "the preset slot is the reference tagged 0x1b05")
  h:assert_eq(PM.ref_index({ refs = PM.file_refs(tags) }, 0x8100), nil, "a feature without a reference has no slot")
  local reuse_state = { profiles = { [1] = { parsed = { refs = { 4 } } } },
    user = { entries = { { id = 4, type = 0x1b05 }, { id = 5, type = 0x1b05 }, { id = 1, type = 0x8101 } } } }
  h:assert_eq(PM.unreferenced_entry(reuse_state, 0x1b05).id, 5, "an orphaned preset entry is reused")
  local too_large, size_error = pcall(PM.write_entry, nil, { user = { entries = {} } }, 9, 0x1b05, string.rep("\0", 256))
  h:assert(not too_large and tostring(size_error):find("directory limit", 1, true),
    "a file beyond the directory's length byte is refused before anything is written")

  -- A keyboard with PROFILE_MANAGEMENT only shows host lighting in host mode
  -- with both cluster and power-mode ownership claimed.
  local function chunk_reports(sub, data, devnum)
    local out = {}
    for offset = 1, #data, 16 do
      out[#out + 1] = report(0x11, devnum or 0x01, sub, 0xca, { data:byte(offset, offset + 15) })
    end
    return out
  end
  -- The live factory profile, trimmed to one 0x1b05 file reference.
  local FACTORY_PROFILE = live_profile:sub(1, 93)
  local function directory(entries)
    local out = {}
    for _, e in ipairs(entries) do
      out[#out + 1] = { id = e.id, type = e.type, flags = 0x40, length = #e.data,
        crc = PM.crc32(e.data), location = e.location }
    end
    return PM.serialize_directory({ entries = out })
  end
  -- The tag list as the firmware pages it: 16 bytes per read, a reference cut
  -- at the end of a page is re-read from its own offset.
  local function tag_reads(sub, devnum, refs)
    local tags = { 0x01, 0x02, 0x12, 0x13, 0x03, 0x0c, 0x0d, 0x0e, 0x0f, 0x07, 0x30 }
    for ref = 0, refs - 1 do
      tags[#tags + 1] = 0xe0 + ref; tags[#tags + 1] = 0x1b; tags[#tags + 1] = 0x05
    end
    tags[#tags + 1] = 0xff
    local out, offset = {}, 0
    while offset < #tags do
      local page = { table.unpack(tags, offset + 1, math.min(offset + 16, #tags)) }
      out[#out + 1] = report(0x11, devnum, sub, 0x1a, page)
      local consumed = 0
      while consumed < #page do
        local tag = page[consumed + 1]
        if tag == 0xff then return out end
        if tag >= 0xe0 then
          if consumed + 3 > #page then break end
          consumed = consumed + 3
        else consumed = consumed + 1 end
      end
      offset = offset + consumed
    end
    return out
  end
  local function pm_reads(sub, user_dir, profile, devnum, refs)
    devnum = devnum or 0x01
    local out = tag_reads(sub, devnum, refs or 1)
    out[#out + 1] = report(0x11, devnum, sub, 0x6a, { 0x03, 0, 1 })
    out[#out + 1] = report(0x11, devnum, sub, 0x8a, {})
    for _, r in ipairs(chunk_reports(sub, user_dir, devnum)) do out[#out + 1] = r end
    out[#out + 1] = report(0x11, devnum, sub, 0x8a, {})
    local factory_dir = directory({ { id = 1, type = 0x8101, data = profile, location = 1 } })
    for _, r in ipairs(chunk_reports(sub, factory_dir, devnum)) do out[#out + 1] = r end
    out[#out + 1] = report(0x11, devnum, sub, 0x8a, {})
    for _, r in ipairs(chunk_reports(sub, profile, devnum)) do out[#out + 1] = r end
    return out
  end
  local function queue_file_write(dev, sub, data, devnum)
    devnum = devnum or 0x01
    dev:queue_read(report(0x11, devnum, sub, 0x2a, {}))
    for _ = 1, math.ceil(#data / 16) do dev:queue_read(report(0x11, devnum, sub, 0x3a, {})) end
    for _, r in ipairs(chunk_reports(sub, data, devnum)) do dev:queue_read(r) end
    dev:queue_read(report(0x11, devnum, sub, 0x7a, {}))
    dev:queue_read(report(0x11, devnum, sub, 0x8a, {}))
    for _, r in ipairs(chunk_reports(sub, data, devnum)) do dev:queue_read(r) end
  end
  local function find_write(writes, sub, fn, byte5)
    for i, w in ipairs(writes) do
      if w.data[3] == sub and w.data[4] == fn and (byte5 == nil or w.data[5] == byte5) then return w, i end
    end
  end
  local function appended_file(writes, sub, first, length)
    local parts, seen = {}, 0
    for i = first, #writes do
      local w = writes[i]
      if w.data[3] == sub and w.data[4] == 0x3a then
        parts[#parts + 1] = string.char(table.unpack(w.data, 5, 20))
        seen = seen + 1
        if seen * 16 >= length then break end
      end
    end
    return table.concat(parts):sub(1, length)
  end
  local user_dir = directory({ { id = 1, type = 0x8101, data = FACTORY_PROFILE, location = 8 } })
  local managed_reads = {
    report(0x10, 0x01, 0x00, 0x1a, { 4, 5, 0x5a }),
    report(0x10, 0x01, 0x00, 0x0a, { 3 }),
    report(0x11, 0x01, 0x03, 0x0a, { 2 }),
    report(0x11, 0x01, 0x03, 0x1a, { 0x80, 0x71 }),
    report(0x11, 0x01, 0x03, 0x1a, { 0x81, 0x01 }),
  }
  for _, r in ipairs(pm_reads(0x02, user_dir, FACTORY_PROFILE)) do managed_reads[#managed_reads + 1] = r end
  for _, r in ipairs({
    report(0x11, 0x01, 0x01, 0x0a, { 0, 0, 1 }),
    report(0x11, 0x01, 0x01, 0x0a, { 0, 0, 0, 0, 2 }),
    report(0x11, 0x01, 0x01, 0x0a, { 0, 0, 0, 1 }),
    report(0x11, 0x01, 0x01, 0x0a, { 0, 1, 0, 0x15 }),
    report(0x11, 0x01, 0x02, 0x6a, { 0, 0, 1 }),
    report(0x11, 0x01, 0x01, 0x5a, { 1, 3, 6 }),
    report(0x11, 0x01, 0x01, 0x8a, {}),
    report(0x11, 0x01, 0x01, 0x7a, { 0, 0, 0, 0, 60, 0x01, 0x2c }),
    report(0x11, 0x01, 0x01, 0x7a, { 1 }),
  }) do managed_reads[#managed_reads + 1] = r end
  local managed = h:open({ pid = 0xc547, key = "1", reads = managed_reads })
  h:assert(managed:initialize(), "profile-managed keyboard initializes")
  local managed_init = managed:writes()
  local claim_mode, claim_at = find_write(managed_init, 0x02, 0x6a, 0x05)
  local claim_control = managed_init[claim_at + 1]
  local timers = managed_init[claim_at + 4]
  h:assert_eq(claim_mode.data[3], 0x02, "claim addresses PROFILE_MANAGEMENT first")
  h:assert_eq(claim_mode.data[4], 0x6a, "claim uses the mode function")
  h:assert_eq(claim_mode.data[5], 0x05, "claim selects host mode")
  h:assert_eq(claim_control.data[4], 0x5a, "claim then takes RGB software control")
  h:assert_eq(claim_control.data[6], 0x03, "claim owns clusters and power modes")
  h:assert_eq(claim_control.data[7], 0x06, "claim subscribes to idle and activity")
  h:assert_eq({ managed_init[claim_at + 2].data[4], managed_init[claim_at + 2].data[6] }, { 0x8a, 0x01 },
    "claim restores full RGB power")
  h:assert_eq(timers.data[8], 0x01, "idle timeout is moved to the firmware's sleep timeout")
  h:assert_eq(timers.data[9], 0x2c, "idle timeout keeps the sleep timeout's low byte")
  local managed_onboard
  managed:queue_read(report(0x11, 0x01, 0x02, 0x6a, { 0, 0, 1 }))
  managed:queue_read(report(0x11, 0x01, 0x02, 0x6a, { 0, 0, 1 }))
  for _, cap in ipairs(managed:serialize().capabilities) do
    if cap.kind == "onboard_profiles" then managed_onboard = cap.data end
  end
  h:assert(managed_onboard, "a tag-managed profile directory is an onboard-profile capability")
  h:assert_eq(managed_onboard.active_slot, 0, "host mode shows no active onboard profile")
  h:assert(managed_onboard.slots_fixed, "profile files cannot be disabled")
  h:assert_eq(managed_onboard.slots[1].index, 1, "slots are the directory's profile ids")
  h:assert(managed_onboard.slots[1].has_rom_default, "a factory copy makes the slot restorable")
  local managed_effects = {}
  for _, effect in ipairs(managed:lighting_descriptor().native_effects or {}) do managed_effects[effect.id] = effect end
  h:assert(managed_effects.signature, "the profile's signature record is offered as a native effect")
  h:assert_eq(managed_effects.signature.params[1].default, { r = 0xff, g = 0, b = 0x81 },
    "signature colours come from the profile")
  h:assert_eq(managed_effects.signature.params[2].default, { r = 0x80, g = 0xaa, b = 0xff },
    "the second signature colour follows")

  managed:clear()
  managed:queue_read(report(0x11, 0x01, 0x01, 0x7a, { 1 }))
  managed:queue_read(report(0x11, 0x01, 0x01, 0x5a, { 1, 0, 0 }))
  managed:queue_read(report(0x11, 0x01, 0x02, 0x6a, { 3, 0, 1 }))
  managed:set_boolean("host_mode", false)
  local release = managed:writes()
  h:assert_eq({ release[1].data[4], release[1].data[8], release[1].data[9] }, { 0x7a, 0, 60 },
    "leaving host mode restores the firmware's idle timeout")
  h:assert_eq(release[2].data[6], 0x00, "leaving host mode releases RGB software control")
  h:assert_eq(release[3].data[5], 0x03, "leaving host mode returns to the onboard profile")

  local closing = h:open({ pid = 0xc547, key = "1", reads = managed_reads })
  h:assert(closing:initialize(), "profile-managed keyboard initializes for close")
  closing:clear()
  closing:queue_read(report(0x11, 0x01, 0x01, 0x7a, { 1 }))
  closing:queue_read(report(0x11, 0x01, 0x01, 0x5a, { 1, 0, 0 }))
  closing:queue_read(report(0x11, 0x01, 0x02, 0x6a, { 3, 0, 1 }))
  closing:close()
  local closed = closing:writes()
  h:assert_eq(closed[#closed - 1].data[6], 0x00, "closing releases RGB software control")
  h:assert_eq(closed[#closed].data[5], 0x03, "closing returns the keyboard to its onboard profile")

  -- In onboard mode an effect is stored in the active profile instead.
  local cycle_profile = PM.parse_profile(FACTORY_PROFILE, 1)
  local cycle_params = { 0, 255, 0, 0, 0, 0, 0x27, 0x10, 100, 0 }
  cycle_profile.leds[2] = { id = 0x15, params = cycle_params }
  cycle_profile.leds[4] = { id = 0x15, params = cycle_params }
  cycle_profile.flags = 0
  local cycle_data = PM.serialize_profile(cycle_profile)
  managed:clear()
  queue_file_write(managed, 0x02, cycle_data)
  queue_file_write(managed, 0x02, directory({ { id = 1, type = 0x8101, data = cycle_data, location = 8 } }))
  managed:queue_read(report(0x11, 0x01, 0x02, 0x9a, {}))
  managed:queue_read(report(0x11, 0x01, 0x02, 0x6a, { 3, 0, 1 }))
  managed:apply({ mode = "native_effect", id = "color_cycle", params = {} })
  local managed_effect = managed:writes()
  h:assert_eq(managed_effect[1].data[4], 0x2a, "an onboard-mode effect opens the profile edit buffer")
  h:assert_eq(appended_file(managed_effect, 0x02, 1, #cycle_data), cycle_data,
    "the effect is written to LED records 1 and 3 with the custom flag")
  local save = find_write(managed_effect, 0x02, 0x7a)
  h:assert_eq({ save.data[5], save.data[6], save.data[7], save.data[8] }, { 0, 8, 0, 93 },
    "the profile is committed to its directory location")
  local activate = find_write(managed_effect, 0x02, 0x9a)
  h:assert_eq({ table.unpack(activate.data, 5, 11) }, { 0x81, 0x01, 0x01, 0x00, 0x01, 0x00, 93 },
    "activation names the profile file, id and length")
  h:assert_eq(find_write(managed_effect, 0x02, 0x6a, 0x05), nil, "an onboard-mode effect does not claim host mode")
  managed:clear()
  managed:apply({ mode = "native_effect", id = "color_cycle", params = {} })
  h:assert_eq(#managed:writes(), 0, "an effect the profile already holds is neither rewritten nor reloaded")

  local static_profile = PM.parse_profile(cycle_data, 1)
  local static_params = { 1, 2, 3, 0x02, 0, 0, 0, 0, 0, 0 }
  static_profile.leds[2] = { id = 0x01, params = static_params }
  static_profile.leds[4] = { id = 0x01, params = static_params }
  local static_data = PM.serialize_profile(static_profile)
  managed:clear()
  queue_file_write(managed, 0x02, static_data)
  queue_file_write(managed, 0x02, directory({ { id = 1, type = 0x8101, data = static_data, location = 8 } }))
  managed:queue_read(report(0x11, 0x01, 0x02, 0x9a, {}))
  managed:queue_read(report(0x11, 0x01, 0x02, 0x6a, { 3, 0, 1 }))
  managed:apply({ mode = "static", color = { r = 1, g = 2, b = 3 } })
  local static_writes = managed:writes()
  h:assert_eq(appended_file(static_writes, 0x02, 1, #static_data), static_data,
    "an onboard-mode static colour is written to LED records 1 and 3")
  h:assert_eq(find_write(static_writes, 0x02, 0x6a, 0x05), nil, "an onboard-mode static colour does not claim host mode")
  managed:clear()
  queue_file_write(managed, 0x02, cycle_data)
  queue_file_write(managed, 0x02, directory({ { id = 1, type = 0x8101, data = cycle_data, location = 8 } }))
  managed:queue_read(report(0x11, 0x01, 0x02, 0x9a, {}))
  managed:queue_read(report(0x11, 0x01, 0x02, 0x6a, { 3, 0, 1 }))
  managed:apply({ mode = "native_effect", id = "color_cycle", params = {} })
  managed:clear()
  local managed_status
  managed:queue_read(report(0x11, 0x01, 0x02, 0x6a, { 3, 0, 1 }))
  managed:queue_read(report(0x11, 0x01, 0x02, 0x6a, { 3, 0, 1 }))
  for _, cap in ipairs(managed:serialize().capabilities) do
    if cap.kind == "onboard_profiles" then managed_status = cap.data end
  end
  h:assert_eq(managed_status.active_slot, 1, "onboard mode reads the firmware's active profile live")

  -- The signature plays from the profile, so applying it hands the LEDs back.
  local signature_profile = PM.parse_profile(cycle_data, 1)
  local signature_params = { 1, 2, 3, 0x80, 0xaa, 0xff, 0, 0, 50, 0 }
  signature_profile.leds[1] = { id = 0x18, params = signature_params }
  signature_profile.leds[3] = { id = 0x19, params = signature_params }
  signature_profile.flags = 3
  local signature_data = PM.serialize_profile(signature_profile)
  managed:clear()
  managed:queue_read(report(0x11, 0x01, 0x02, 0x6a, { 0, 0, 1 }))
  managed:queue_read(report(0x11, 0x01, 0x01, 0x5a, { 1, 3, 6 }))
  managed:queue_read(report(0x11, 0x01, 0x01, 0x8a, {}))
  managed:queue_read(report(0x11, 0x01, 0x01, 0x7a, { 0, 0, 0, 0, 60, 0x01, 0x2c }))
  managed:queue_read(report(0x11, 0x01, 0x01, 0x7a, { 1 }))
  managed:queue_read(report(0x11, 0x01, 0x01, 0x1a, {}))
  managed:set_boolean("host_mode", true)
  local back_to_host = managed:writes()
  h:assert_eq(back_to_host[1].data[5], 0x05, "turning host mode on claims the LEDs first")
  h:assert_eq(back_to_host[5].data[8], 0x01, "re-entering host mode moves the idle timeout again")
  h:assert_eq(back_to_host[#back_to_host].data[4], 0x1a, "then the last effect plays live")
  managed:clear()
  queue_file_write(managed, 0x02, signature_data)
  queue_file_write(managed, 0x02, directory({ { id = 1, type = 0x8101, data = signature_data, location = 8 } }))
  managed:queue_read(report(0x11, 0x01, 0x02, 0x9a, {}))
  managed:queue_read(report(0x11, 0x01, 0x02, 0x6a, { 0, 0, 1 }))
  managed:queue_read(report(0x11, 0x01, 0x01, 0x7a, { 1 }))
  managed:queue_read(report(0x11, 0x01, 0x01, 0x5a, { 1, 0, 0 }))
  managed:queue_read(report(0x11, 0x01, 0x02, 0x6a, { 3, 0, 1 }))
  managed:apply({ mode = "native_effect", id = "signature",
    params = { color1 = { r = 1, g = 2, b = 3 }, brightness = 50 } })
  local signature_writes = managed:writes()
  h:assert_eq(appended_file(signature_writes, 0x02, 1, #signature_data), signature_data,
    "the signature's colours and brightness go to LED records 0 and 2")
  h:assert_eq(signature_writes[#signature_writes].data[5], 0x03, "the signature ends in onboard mode")
  h:assert_eq(signature_writes[#signature_writes - 1].data[6], 0x00, "the signature releases software control")
  h:assert_eq(signature_writes[#signature_writes - 2].data[4], 0x7a, "the signature gives the idle timeout back")

  managed:clear()
  managed:queue_read(report(0x11, 0x01, 0x02, 0x6a, { 0, 0, 1 }))
  managed:queue_read(report(0x11, 0x01, 0x01, 0x5a, { 1, 3, 6 }))
  managed:queue_read(report(0x11, 0x01, 0x01, 0x8a, {}))
  managed:queue_read(report(0x11, 0x01, 0x01, 0x7a, { 0, 0, 0, 0, 60, 0x01, 0x2c }))
  managed:queue_read(report(0x11, 0x01, 0x01, 0x7a, { 1 }))
  managed:set_boolean("host_mode", true)
  h:assert_eq(#managed:writes(), 5, "host mode after the signature claims the LEDs and plays nothing")
  managed:clear()
  managed:queue_read(report(0x11, 0x01, 0x01, 0x5a, { 1, 3, 6 }))
  managed:queue_read(report(0x11, 0x01, 0x01, 0x8a, {}))
  managed:queue_read(report(0x11, 0x01, 0x01, 0x1a, {}))
  managed:apply({ mode = "native_effect", id = "color_cycle", params = {} })
  managed_effect = managed:writes()
  h:assert_eq(managed_effect[1].data[4], 0x5a, "a live effect in host mode renews the software-control claim")
  h:assert_eq(find_write(managed_effect, 0x02, 0x6a), nil, "host mode is not re-sent while it holds")
  h:assert_eq(managed_effect[3].data[4], 0x1a, "the effect follows the claim")
  h:assert_eq(managed_effect[3].data[6], 1, "the effect uses the slot the firmware reports")
  managed:clear()
  managed:queue_event(report(0x11, 0x01, 0x01, 0x10, { 0 }))
  managed:queue_event(report(0x11, 0x01, 0x01, 0x10, { 1 }))
  managed:pump_events()
  h:assert_eq(#managed:writes(), 0, "the idle/active pair that follows a claim is ignored")

  -- FULL_KEY_CUSTOMIZATION keyboards take keys over through one preset file
  -- per layer in PROFILE_MANAGEMENT flash and report them as triggers.
  local fkc_reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 4 }),
    report(0x11, 0xff, 0x04, 0x0a, { 3 }),
    report(0x11, 0xff, 0x04, 0x1a, { 0x81, 0x01 }),
    report(0x11, 0xff, 0x04, 0x1a, { 0x1b, 0x05 }),
    report(0x11, 0xff, 0x04, 0x1a, { 0x1b, 0x10 }),
  }
  local fkc_user_dir = directory({ { id = 1, type = 0x8101, data = live_profile, location = 8 } })
  for _, r in ipairs(pm_reads(0x01, fkc_user_dir, live_profile, 0xff, 4)) do fkc_reads[#fkc_reads + 1] = r end
  fkc_reads[#fkc_reads + 1] = report(0x11, 0xff, 0x03, 0x0a, { 3 })
  fkc_reads[#fkc_reads + 1] = report(0x11, 0xff, 0x03, 0x1a, { 0x01, 0x4c, 0x01, 0x22, 0x00, 0x4e })
  local fkc_dev = h:open({ pid = 0xc356, reads = fkc_reads })
  h:assert(fkc_dev:initialize(), "full-key-customization keyboard initializes")
  local fkc_status = fkc_dev:key_remap_status()
  h:assert_eq(#fkc_status.buttons, 3, "every control-list entry is a remappable key")
  h:assert_eq(fkc_status.buttons[2].label, "Standard Key A", "keys are labelled by control id")
  h:assert_eq(fkc_status.buttons[3].label, "Scroll Lock", "legacy control ids keep their names")
  h:assert(not fkc_status.requires_host_mode, "onboard key assignments do not depend on host mode")

  local preset = FKC.disable_preset({ 1 })
  local profile_with_ref = live_profile:sub(1, 91) .. "\0\2" .. live_profile:sub(94)
  local dir_with_preset = directory({
    { id = 1, type = 0x8101, data = live_profile, location = 8 },
    { id = 2, type = 0x1b05, data = preset, location = 1 },
  })
  local dir_with_ref = directory({
    { id = 1, type = 0x8101, data = profile_with_ref, location = 8 },
    { id = 2, type = 0x1b05, data = preset, location = 1 },
  })
  fkc_dev:clear()
  queue_file_write(fkc_dev, 0x01, preset, 0xff)
  queue_file_write(fkc_dev, 0x01, dir_with_preset, 0xff)
  queue_file_write(fkc_dev, 0x01, profile_with_ref, 0xff)
  queue_file_write(fkc_dev, 0x01, dir_with_ref, 0xff)
  fkc_dev:queue_read(report(0x11, 0xff, 0x02, 0x3a, { 1, 1 }))
  fkc_dev:queue_read(report(0x11, 0xff, 0x01, 0x9a, {}))
  fkc_dev:queue_read(report(0x11, 0xff, 0x01, 0x6a, { 3, 0, 1 }))
  fkc_dev:queue_read(report(0x11, 0xff, 0x01, 0x9a, {}))
  fkc_dev:set_button_mapping({ cid = 0x0122,
    base = { type = "disable" }, shifted = { type = "native" } })
  local fkc_writes = fkc_dev:writes()
  h:assert_eq(appended_file(fkc_writes, 0x01, 1, #preset), preset,
    "the taken-over key is written as a disabled row in a new preset file")
  local preset_save = find_write(fkc_writes, 0x01, 0x7a)
  h:assert_eq({ preset_save.data[5], preset_save.data[6], preset_save.data[8] }, { 0, 1, #preset },
    "the preset is committed to the first free sector")
  local _, preset_save_at = find_write(fkc_writes, 0x01, 0x7a)
  local after_preset = { table.unpack(fkc_writes, preset_save_at + 1) }
  local dir_begin = find_write(after_preset, 0x01, 0x2a)
  h:assert_eq(dir_begin.data[6], #dir_with_preset, "the directory gains the preset's entry")
  local dir_save = find_write(after_preset, 0x01, 0x7a)
  h:assert_eq({ table.unpack(dir_save.data, 5, 12) }, { 0, 0, 0, #dir_with_preset, dir_with_preset:byte(1, 4) },
    "the directory is committed under its own header checksum")
  local fkc_activate, fkc_activate_at = find_write(fkc_writes, 0x01, 0x9a)
  h:assert_eq({ table.unpack(fkc_activate.data, 5, 9) }, { 0x81, 0x01, 0x01, 0x00, 0x01 },
    "the profile that now references the preset is activated first")
  local preset_activate = fkc_writes[#fkc_writes]
  h:assert_eq({ table.unpack(preset_activate.data, 3, 11) }, { 0x01, 0x9a, 0x1b, 0x05, 0x01, 0x00, 0x02, 0x00, #preset },
    "the preset file is configured last so the firmware keeps it loaded")
  h:assert(find_write({ table.unpack(fkc_writes, fkc_activate_at + 1) }, 0x01, 0x6a),
    "the profile activation is followed by a mode read")

  fkc_dev:clear()
  fkc_dev:set_button_mapping({ cid = 0x0122,
    base = { type = "disable" }, shifted = { type = "native" } })
  h:assert_eq(#fkc_dev:writes(), 0, "a mapping that produces the same row writes nothing")

  fkc_dev:clear()
  fkc_dev:queue_event(report(0x11, 0xff, 0x02, 0x10, { 0x01 }))
  local fkc_pressed = fkc_dev:pump_events()
  h:assert_eq(fkc_pressed[1].pressed[1], 0x0122, "a base-layer bitmap names the key by its row index")
  fkc_dev:queue_event(report(0x11, 0xff, 0x02, 0x10, { 0x01 }))
  local fkc_held = fkc_dev:pump_events()
  h:assert_eq(#fkc_held[1].pressed + #fkc_held[1].released, 0, "a repeated bitmap of the same key changes nothing")
  fkc_dev:queue_event(report(0x11, 0xff, 0x02, 0x10, {}))
  local fkc_released = fkc_dev:pump_events()
  h:assert_eq(fkc_released[1].released[1], 0x0122, "an empty bitmap releases the key")
  fkc_dev:queue_event(report(0x11, 0xff, 0x02, 0x00, { 0x00, 0xff, 0xff }))
  h:assert_eq(fkc_dev:pump_events()[1].pressed[1], 0x0122, "a base-layer list names the key by its row index")
  local empty_list = {}
  for _ = 1, 15 do empty_list[#empty_list + 1] = 0xff end
  fkc_dev:queue_event(report(0x11, 0xff, 0x02, 0x00, empty_list))
  h:assert_eq(fkc_dev:pump_events()[1].released[1], 0x0122, "a list of padding releases the key")

  -- The layer key is a firmware G-shift row in the base preset; the shifted
  -- actions live in the G-shift layer's own preset, so the host's layer
  -- state never touches flash.
  local shifted_base = FKC.preset({ [0] = FKC.GSHIFT_ROW, [1] = FKC.native_row({ type = "disable" }) })
  local dir_shifted_base = directory({
    { id = 1, type = 0x8101, data = profile_with_ref, location = 8 },
    { id = 2, type = 0x1b05, data = shifted_base, location = 1 },
  })
  fkc_dev:clear()
  queue_file_write(fkc_dev, 0x01, shifted_base, 0xff)
  queue_file_write(fkc_dev, 0x01, dir_shifted_base, 0xff)
  fkc_dev:queue_read(report(0x11, 0xff, 0x02, 0x3a, { 1, 1 }))
  fkc_dev:queue_read(report(0x11, 0xff, 0x01, 0x9a, {}))
  fkc_dev:queue_read(report(0x11, 0xff, 0x01, 0x6a, { 3, 0, 1 }))
  fkc_dev:queue_read(report(0x11, 0xff, 0x01, 0x9a, {}))
  fkc_dev:set_button_mapping({ cid = 0x014c, base = { type = "layer_shift" }, shifted = { type = "native" } })
  local layer_key_writes = fkc_dev:writes()
  h:assert_eq(appended_file(layer_key_writes, 0x01, 1, #shifted_base), shifted_base,
    "the layer key is written as a G-shift row of the base preset")
  h:assert_eq(find_write(layer_key_writes, 0x01, 0x2a, 0).data[6], #shifted_base,
    "the base preset keeps its file and grows in place")

  local gshift_preset = FKC.disable_preset({ 2 })
  local profile_two_layers = profile_with_ref:sub(1, 95) .. "\0\3" .. profile_with_ref:sub(98)
  local dir_gshift = directory({
    { id = 1, type = 0x8101, data = profile_with_ref, location = 8 },
    { id = 2, type = 0x1b05, data = shifted_base, location = 1 },
    { id = 3, type = 0x1b05, data = gshift_preset, location = 2 },
  })
  local dir_two_layers = directory({
    { id = 1, type = 0x8101, data = profile_two_layers, location = 8 },
    { id = 2, type = 0x1b05, data = shifted_base, location = 1 },
    { id = 3, type = 0x1b05, data = gshift_preset, location = 2 },
  })
  fkc_dev:clear()
  queue_file_write(fkc_dev, 0x01, gshift_preset, 0xff)
  queue_file_write(fkc_dev, 0x01, dir_gshift, 0xff)
  queue_file_write(fkc_dev, 0x01, profile_two_layers, 0xff)
  queue_file_write(fkc_dev, 0x01, dir_two_layers, 0xff)
  fkc_dev:queue_read(report(0x11, 0xff, 0x02, 0x3a, { 1, 1 }))
  fkc_dev:queue_read(report(0x11, 0xff, 0x01, 0x9a, {}))
  fkc_dev:queue_read(report(0x11, 0xff, 0x01, 0x6a, { 3, 0, 1 }))
  fkc_dev:queue_read(report(0x11, 0xff, 0x01, 0x9a, {}))
  fkc_dev:set_button_mapping({ cid = 0x004e,
    base = { type = "native" }, shifted = { type = "open_app", path = "calc" } })
  local gshift_writes = fkc_dev:writes()
  h:assert_eq(appended_file(gshift_writes, 0x01, 1, #gshift_preset), gshift_preset,
    "a shifted action is a disabled row in the G-shift layer's preset")
  local gshift_save = find_write(gshift_writes, 0x01, 0x7a)
  h:assert_eq({ gshift_save.data[5], gshift_save.data[6] }, { 0, 2 }, "the G-shift preset takes the next free sector")
  local profile_rewrites = 0
  for _, w in ipairs(gshift_writes) do
    if w.data[3] == 0x01 and w.data[4] == 0x2a and w.data[6] == #profile_two_layers then profile_rewrites = profile_rewrites + 1 end
  end
  h:assert_eq(profile_rewrites, 1, "the profile is rewritten once to reference the G-shift preset")
  local configures = {}
  for _, w in ipairs(gshift_writes) do
    if w.data[3] == 0x01 and w.data[4] == 0x9a then configures[#configures + 1] = { w.data[5], w.data[6], w.data[8], w.data[9] } end
  end
  h:assert_eq(configures, { { 0x81, 0x01, 0x00, 0x01 }, { 0x1b, 0x05, 0x00, 0x03 } },
    "only the changed layer's preset is configured after the profile")

  fkc_dev:clear()
  fkc_dev:key_remap_layer(true)
  fkc_dev:key_remap_layer(false)
  h:assert_eq(#fkc_dev:writes(), 0, "the host's layer shift writes nothing to a layer-preset keyboard")

  fkc_dev:queue_event(report(0x11, 0xff, 0x02, 0x50, { 0x01 }))
  local gshift_pressed = fkc_dev:pump_events()
  h:assert_eq(gshift_pressed[1].pressed, { 0x014c, 0x004e },
    "a G-shift-layer bitmap reports the layer key before the key, by that layer's row index")
  fkc_dev:queue_event(report(0x11, 0xff, 0x02, 0x50, {}))
  local gshift_released = fkc_dev:pump_events()
  h:assert_eq(#gshift_released[1].released, 2, "releasing the G-shift layer releases the layer key too")
end

local function lighting_power_tests(h)
  local sent, now = {}, 0
  halod.monotonic_ms = function() return now end
  local function feature(_, code, func, params)
    sent[#sent + 1] = { code = code, func = func, params = { (params or ""):byte(1, -1) } }
    if code == 0x8071 and func == 0x70 then return string.char(0, 0x00, 0x05, 0, 60, 0x01, 0x2c) end
    return ""
  end
  local lighting = halod.require("lib.hidpp2.lighting")({ bytes = string.char, feature = feature,
    retry = function(fn, ...) return fn(...) end, sender = function(_, report) return report:byte(2) end,
    rgb_effects = 0x8071, profile_management = 0x8101,
    pm = { HOST_MODE = 5, set_mode = function() end } })
  local dev = { hidpp = { devnum = 1, features = { [0x8071] = 9, [0x8101] = 0x0f } },
    lighting = { host = true } }
  local function event(active)
    return string.char(0x11, 1, 9, 0x10, active, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
  end

  lighting.restore_rgb_control(dev)
  h:assert_eq(sent[1], { code = 0x8071, func = 0x50, params = { 1, 3, 6 } },
    "the claim subscribes to idle and activity together")
  local function timer_writes()
    local out = {}
    for _, packet in ipairs(sent) do
      if packet.func == 0x70 and packet.params[1] == 1 then out[#out + 1] = packet.params end
    end
    return out
  end
  h:assert_eq(timer_writes(), { { 1, 0x00, 0x05, 0x01, 0x2c, 0x01, 0x2c } },
    "moving the idle timeout writes back the power-mode flags it read")
  h:assert_eq(lighting.user_activity_report(dev, event(0)), false, "the G915 X idle report is recognised")
  h:assert_eq(lighting.user_activity_report(dev, event(1)), true, "the G915 X activity report is recognised")

  now = 2000
  sent = {}
  lighting.sleep_lighting(dev)
  h:assert_eq(sent, { { code = 0x8071, func = 0x80, params = { 1, 3 } } },
    "idle only sets power mode off: rewriting the subscription makes the firmware report activity at once")
  h:assert(dev.lighting.sleeping, "idle leaves the LEDs waiting for activity")
  sent = {}
  lighting.release_rgb_control(dev)
  h:assert_eq(timer_writes(), { { 1, 0x00, 0x05, 0, 60, 0x01, 0x2c } },
    "releasing restores the idle timeout with the power-mode flags it read")
end

local function feature_decode_tests(h)
  for status, expected in pairs({ [0] = "discharging", [1] = "charging", [2] = "charging", [3] = "full",
      [4] = "charging", [5] = "unknown", [6] = "unknown", [7] = "unknown" }) do
    local unified = h:open({ pid = 0xc0de, reads = {
      report(0x10, 0xff, 0, 0x0a, { 2 }),
      report(0x11, 0xff, 2, 0x0a, { 1 }),
      report(0x11, 0xff, 2, 0x1a, { 0x10, 0x04 }),
      report(0x11, 0xff, 1, 0x1a, { 80, 0, status }),
    } })
    h:assert(unified:initialize(), "unified battery status fixture initializes")
    h:assert_eq(unified:get_batteries()[1].status, expected,
      string.format("unified battery status %d is %s", status, expected))
  end

  local function dpi_list_dev(list)
    local dev = h:open({ pid = 0xc0de, reads = {
      report(0x10, 0xff, 0x00, 0x0a, { 2 }),
      report(0x11, 0xff, 0x02, 0x0a, { 2 }),
      report(0x11, 0xff, 0x02, 0x1a, { 0x22, 0x01 }),
      report(0x11, 0xff, 0x02, 0x1a, { 0x1d, 0x4b }),
      report(0x11, 0xff, 0x01, 0x1a, list),
      report(0x11, 0xff, 0x01, 0x2a, { 0, 0x03, 0x20 }),
    } })
    h:assert(dev:initialize(), "DPI list fixture initializes")
    return dev
  end
  local full_list = dpi_list_dev({ 0, 0x01, 0x90, 0x03, 0x20, 0x04, 0xb0, 0x06, 0x40, 0x07, 0xd0, 0x09, 0x60,
    0x0c, 0x80 })
  h:assert_eq(full_list:dpi_status().available_dpis, { 400, 800, 1200, 1600, 2000, 2400, 3200 },
    "a list that fills the reply parses all seven values without a terminator")
  local list_requests = 0
  for _, w in ipairs(full_list:writes()) do
    if w.data[3] == 0x01 and w.data[4] == 0x1a then
      list_requests = list_requests + 1
      h:assert_eq({ w.data[5], w.data[6], w.data[7] }, { 0, 0, 0 }, "the DPI list request names sensor 0 only")
    end
  end
  h:assert_eq(list_requests, 1, "the DPI list is one request")
  local ranged = dpi_list_dev({ 0, 0x01, 0x90, 0xe0, 0x64, 0x06, 0x72 }):dpi_status().available_dpis
  h:assert_eq(#ranged, 14, "a range expands by its step and ends on its last value")
  h:assert_eq({ ranged[1], ranged[13], ranged[14] }, { 400, 1600, 1650 },
    "a range end off the step grid is kept")
  h:assert_eq(dpi_list_dev({ 0, 0x03, 0x20, 0x01, 0x90, 0x03, 0x20 }):dpi_status().available_dpis, { 400, 800 },
    "the DPI list is sorted without duplicates")
  local other_sensor = dpi_list_dev({ 1, 0x01, 0x90, 0x03, 0x20 })
  local current_reads = 0
  for _, w in ipairs(other_sensor:writes()) do
    if w.data[3] == 0x01 and w.data[4] == 0x2a then current_reads = current_reads + 1 end
  end
  h:assert_eq(current_reads, 0, "a DPI list echoing another sensor publishes no DPI control")

  local child_rate = h:open({ key = "1", reads = {
    report(0x10, 0x01, 0x00, 0x1a, { 4, 5, 0x5a }),
    report(0x10, 0x01, 0x00, 0x0a, { 2 }),
    report(0x11, 0x01, 0x02, 0x0a, { 1 }),
    report(0x11, 0x01, 0x02, 0x1a, { 0x80, 0x61 }),
    report(0x11, 0x01, 0x01, 0x1a, { 0, 0x09 }),
    report(0x11, 0x01, 0x01, 0x2a, { 3 }),
  } })
  h:assert(child_rate:initialize(), "receiver child report-rate fixture initializes")
  local child_rate_writes = child_rate:writes()
  h:assert_eq({ child_rate_writes[6].data[4], child_rate_writes[6].data[5] }, { 0x2a, 1 },
    "a receiver child reads its report rate for the gaming wireless connection")
  local function eq_range(info)
    local dev = h:open({ pid = 0xc0de, reads = {
      report(0x10, 0xff, 0x00, 0x0a, { 2 }),
      report(0x11, 0xff, 0x02, 0x0a, { 1 }),
      report(0x11, 0xff, 0x02, 0x1a, { 0x83, 0x10 }),
      report(0x11, 0xff, 0x01, 0x0a, info),
      report(0x11, 0xff, 0x01, 0x1a, { 0, 0, 31, 0, 250 }),
      report(0x11, 0xff, 0x01, 0x2a, { 0, 0 }),
    } })
    h:assert(dev:initialize(), "equalizer range fixture initializes")
    local band = dev:get_equalizer().bands[1]
    return { band.min, band.max }
  end
  h:assert_eq(eq_range({ 2, 12, 0, 0, 0 }), { -12.0, 12.0 }, "zero bounds mean the symmetric range")
  h:assert_eq(eq_range({ 2, 12, 0, 0, 6 }), { 0.0, 6.0 }, "a zero minimum with a set maximum is a real bound")
  h:assert_eq(eq_range({ 2, 12, 0, 0xfa, 0 }), { -6.0, 0.0 }, "a zero maximum with a set minimum is a real bound")

end

local function receiver_pairing_tests(h)
  local callbacks = plugin()
  local frame = wire_frame
  local ACK_B2 = frame(0x10, 0xff, 0x80, 0xb2, {})
  local function receiver(replies, children)
    return { transport = fake_transport(replies), match = { pid = 0xc52b },
      receiver = { name = "Logitech Unifying Receiver", max_slots = 6 }, pairing_children = children }
  end
  local function event(dev, frame) return hid_event(callbacks, dev, frame) end
  local function connection(slot, info) return frame(0x10, slot, 0x41, 0x04, { info, 0x40, 0xb0 }) end
  local LOCK_CLOSED = frame(0x10, 0xff, 0x4a, 0x00, { 0x00 })
  local MOUSE = { index = 1, id = "logitech-12345678", name = "Logitech M720" }

  local seeded = receiver({
    frame(0x10, 0xff, 0x81, 0x00, { 0, 0x09, 0 }),
    frame(0x10, 0xff, 0x8f, 0x83, { 0xb5, 0x02 }),
    connection(1, 0x02),
    connection(2, 0x42),
    frame(0x10, 0xff, 0x80, 0x02, {}),
  })
  h:assert(callbacks.initialize(seeded).ok, "a receiver initializes")
  h:assert_eq(#seeded.transport.written, 3, "flags that are already set are not written again")
  local seed_write = seeded.transport.written[#seeded.transport.written]
  h:assert_eq(seed_write, { 0x10, 0xff, 0x80, 0x02, 0x02, 0, 0 },
    "initialization asks the receiver to announce every paired slot")
  h:assert_eq(#seeded.transport.deferred, 0, "initialization consumes the announcements it asked for")
  seeded.pairing_children = { MOUSE, { index = 2, id = "logitech-87654321", name = "Logitech K270" } }
  local seeded_slots = callbacks.pairing_status(seeded).slots
  h:assert_eq({ seeded_slots[1].connected, seeded_slots[2].connected }, { true, false },
    "a slot is connected only while its last announcement has the link established")
  event(seeded, connection(1, 0x42))
  local OTHER = frame(0x11, 0x01, 0x05, 0x00, {})
  local unacknowledged = receiver({
    frame(0x10, 0xff, 0x81, 0x00, { 0, 0x09, 0 }),
    frame(0x10, 0xff, 0x8f, 0x83, { 0xb5, 0x02 }),
    connection(3, 0x02),
    OTHER,
    connection(4, 0x42),
  })
  h:assert(callbacks.initialize(unacknowledged).ok, "a receiver that never acknowledges the announcement initializes")
  h:assert_eq({ unacknowledged.slot_online[3], unacknowledged.slot_online[4] }, { true, false },
    "announcements are collected until the receiver goes quiet")
  h:assert_eq(unacknowledged.transport.deferred, { OTHER }, "other reports during the announcement are deferred")
  h:assert(not callbacks.pairing_status(seeded).slots[1].connected, "a link-lost announcement disconnects the slot")
  h:assert(not callbacks.pairing_status(receiver({}, { MOUSE })).slots[1].connected,
    "a slot never announced is not reported connected")

  local KINDS = { [1] = "keyboard", [2] = "mouse", [3] = "keyboard", [4] = "other", [7] = "other",
    [8] = "mouse", [9] = "mouse", [0x0a] = "other", [0x0d] = "headset" }
  for kind, expected in pairs(KINDS) do
    local listed = receiver({
      frame(0x10, 0xff, 0x81, 0x02, { 0, 1 }),
      frame(0x11, 0xff, 0x83, 0xb5, { 0x20, 0, 0, 0x40, 0xb0, 0, 0, kind }),
      frame(0x11, 0xff, 0x83, 0xb5, { 0x30, 0x12, 0x34, 0x56, 0x78 }),
      frame(0x11, 0xff, 0x83, 0xb5, { 0x40, 0 }),
    })
    listed.receiver.max_slots = 1
    local record = callbacks.enumerate_controllers(listed)[1]
    h:assert_eq(record.device_type, expected, string.format("pairing kind 0x%02x is a %s", kind, expected))
    h:assert_eq(record.extra.kind, kind, string.format("pairing kind 0x%02x reaches the child", kind))
  end

  local cancelled = receiver({ ACK_B2 })
  callbacks.start_pairing(cancelled, 30)
  callbacks.stop_pairing(cancelled)
  event(cancelled, LOCK_CLOSED)
  h:assert_eq(callbacks.pairing_status(cancelled).state, "idle", "a cancelled pairing returns to idle")

  local expired = receiver({ ACK_B2 })
  callbacks.start_pairing(expired, 30)
  local expired_outcome = event(expired, LOCK_CLOSED)
  h:assert(expired_outcome.children_changed == nil, "a lock closing with no linked device registers nothing")
  h:assert(callbacks.pairing_status(expired).state ~= "paired", "a lock closing with no linked device is not paired")

  local known = receiver({ ACK_B2 }, { MOUSE })
  callbacks.start_pairing(known, 30)
  event(known, connection(1, 0x02))
  h:assert_eq(callbacks.pairing_status(known).state, "listening", "a known slot reconnecting is not a pairing")
  event(known, connection(3, 0x42))
  h:assert_eq(callbacks.pairing_status(known).state, "listening", "a new slot without a link is not a pairing")
  event(known, connection(3, 0x02))
  h:assert_eq(callbacks.pairing_status(known).state, "paired", "a new slot with a link is a pairing")
  event(known, LOCK_CLOSED)
  h:assert_eq(callbacks.pairing_status(known).state, "paired", "the lock closing keeps the completed pairing")

  local full = receiver({ frame(0x10, 0xff, 0x8f, 0x80, { 0xb2, 0x05 }) })
  local opened, open_error = pcall(callbacks.start_pairing, full, 30)
  h:assert(not opened and tostring(open_error):find("no free pairing slot", 1, true),
    "a refused lock-open reports a full receiver")
  h:assert_eq(callbacks.pairing_status(full).state, "idle", "a refused lock-open never listens")
  h:assert_eq(full.transport.written[1], { 0x10, 0xff, 0x80, 0xb2, 0x01, 0, 30 }, "the lock-open carries the timeout")

  local refused = receiver({ frame(0x10, 0xff, 0x8f, 0x80, { 0xb2, 0x03 }) }, { MOUSE })
  h:assert(not pcall(callbacks.unpair, refused, 1), "a refused unpair fails")
  h:assert_eq(#callbacks.pairing_status(refused).slots, 1, "a refused unpair keeps the child listed")
  local unpaired = receiver({ ACK_B2 }, { MOUSE })
  callbacks.unpair(unpaired, 1)
  h:assert_eq(unpaired.transport.written[1], { 0x10, 0xff, 0x80, 0xb2, 0x03, 1, 0 }, "the unpair names the slot")
  h:assert_eq(#callbacks.pairing_status(unpaired).slots, 0, "an acknowledged unpair removes the child")
  local silent = receiver({}, { MOUSE })
  h:assert(not pcall(callbacks.unpair, silent, 1), "an unanswered unpair fails")
  h:assert_eq(#callbacks.pairing_status(silent).slots, 1, "an unanswered unpair keeps the child listed")

  local clock = 0
  halod.monotonic_ms = function() return clock end
  local burst = receiver({}, { MOUSE })
  local announced = {}
  for slot = 1, 3 do announced[slot] = event(burst, connection(slot, 0x02)).children_changed end
  h:assert_eq({ announced[1], announced[2], announced[3] }, { true, nil, nil },
    "a burst of slot announcements requests one rescan")
  callbacks.enumerate_controllers(burst)
  h:assert(event(burst, connection(2, 0x02)).children_changed, "an announcement after the rescan requests another")
  clock = clock + 5000
  h:assert(event(burst, connection(3, 0x02)).children_changed, "an unanswered rescan request expires")
  local sleeping = receiver({}, { MOUSE })
  local lost = event(sleeping, connection(1, 0x42))
  h:assert_eq({ lost.state_changed, lost.children_changed }, { true, nil },
    "a paired slot losing its link updates its state without a rescan")
end

local function g560_reads()
  local reads = {
    report(0x11, 0xff, 0x00, 0x0a, { 1 }),
    report(0x11, 0xff, 0x01, 0x0a, { 9 }),
  }
  for _, code in ipairs({ 0x0001, 0x0003, 0x0005, 0x8070, 0x8010, 0x8310, 0x8320, 0x8040, 0x8305 }) do
    reads[#reads + 1] = report(0x11, 0xff, 0x01, 0x1a, { code >> 8, code & 0xff })
  end
  local name = "G560 Gaming Speaker"
  reads[#reads + 1] = report(0x11, 0xff, 0x03, 0x0a, { #name })
  for offset = 0, #name - 1, 16 do
    reads[#reads + 1] = report(0x11, 0xff, 0x03, 0x1a, { name:byte(offset + 1, math.min(#name, offset + 16)) })
  end
  reads[#reads + 1] = report(0x11, 0xff, 0x03, 0x2a, { 14 })
  reads[#reads + 1] = report(0x11, 0xff, 0x02, 0x0a, { 1, 0x5a, 0x0b, 0x12, 0x34, 0, 0x08, 0x0a, 0x78 })
  reads[#reads + 1] = report(0x11, 0xff, 0x05, 0x0a, { 1 })
  reads[#reads + 1] = report(0x11, 0xff, 0x04, 0x0a, { 4, 0, 3, 0, 5 })
  for zone = 0, 3 do
    reads[#reads + 1] = report(0x11, 0xff, 0x04, 0x1a, { zone, 0, zone + 1, 5 })
    for slot, id in ipairs({ 0x00, 0x01, 0x03, 0x07, 0x0a }) do
      reads[#reads + 1] = report(0x11, 0xff, 0x04, 0x2a, { zone, slot - 1, 0, id })
    end
  end
  reads[#reads + 1] = report(0x11, 0xff, 0x04, 0x8a, {})
  reads[#reads + 1] = report(0x11, 0xff, 0x06, 0x0a, { 10, 26, 0, 0xec, 6 })
  reads[#reads + 1] = report(0x11, 0xff, 0x06, 0x1a, { 0, 0, 32, 0, 64, 0, 125, 0, 250, 1, 244, 3, 232, 7, 208 })
  reads[#reads + 1] = report(0x11, 0xff, 0x06, 0x1a, { 7, 15, 160, 31, 64, 62, 128 })
  reads[#reads + 1] = report(0x11, 0xff, 0x06, 0x2a, {})
  reads[#reads + 1] = report(0x11, 0xff, 0x09, 0x0a, { 50 })
  reads[#reads + 1] = report(0x11, 0xff, 0x08, 0x0a, { 0, 100, 4, 0 })
  reads[#reads + 1] = report(0x11, 0xff, 0x08, 0x1a, { 0, 50 })
  return reads
end

local function discovery_tests(h)
  local callbacks = plugin()

  local dropped = silent_windows({ pid = 0xc352, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),
    GAP,
    report(0x11, 0xff, 0x02, 0x1a, { 0x1d, 0x4b }),
  } })
  local dropped_ok, dropped_init = pcall(function() return dropped:initialize() end)
  h:assert(dropped_ok and dropped_init, "a walk with one dropped entry initializes")
  local dropped_writes = dropped:writes()
  h:assert_eq(#dropped_writes, 4, "a dropped entry costs one repeated request, not a new walk")
  h:assert_eq({ dropped_writes[3].data[4], dropped_writes[3].data[5], dropped_writes[4].data[4],
    dropped_writes[4].data[5] }, { 0x1a, 1, 0x1a, 1 }, "the repeat asks for the same entry")

  local late = silent_windows({ pid = 0xc352, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 2 }),
    GAP,
    report(0x11, 0xff, 0x02, 0x1a, { 0x10, 0x00 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x10, 0x00 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x1d, 0x4b }),
  } })
  h:assert(late:initialize(), "a walk with a late duplicate reply initializes")
  local _, late_connection = pcall(function() return late:connection_status().connection_type end)
  h:assert_eq(late_connection, "wired",
    "a late reply for an earlier entry is not taken as the next entry")

  local wide = string.char(0x12, 0x01, 0x05, 0x00) .. string.rep("\x5a", 60)
  local wide_rx = { match = { pid = 0xc52b }, receiver = { name = "Logitech Unifying Receiver", max_slots = 6 },
    transport = fake_transport({ wide, wire_frame(0x10, 0xff, 0x80, 0xb2, {}) }) }
  callbacks.start_pairing(wide_rx, 30)
  h:assert_eq(#wide_rx.transport.deferred[1], 64, "a 64-byte report read during a request is deferred whole")

  local function fn_dev()
    local dev = h:open({ pid = 0xc352, reads = {
      report(0x10, 0xff, 0x00, 0x0a, { 2 }),
      report(0x11, 0xff, 0x02, 0x0a, { 1 }),
      report(0x11, 0xff, 0x02, 0x1a, { 0x40, 0xa3, 0, 0 }),
      report(0x11, 0xff, 0x01, 0x0a, { 0xff, 1, 0, 1 }),
    } })
    h:assert(dev:initialize(), "fn-inversion broadcast fixture initializes")
    dev:clear()
    return dev
  end
  local function changed(outcomes)
    for _, outcome in ipairs(outcomes) do if outcome.state_changed then return true end end
    return false
  end
  local function only_fn_read(dev, message)
    local writes = dev:writes()
    h:assert_eq(#writes, 1, message .. ": one request")
    local first = writes[1] and writes[1].data or {}
    h:assert_eq({ first[3], first[4], first[5] }, { 0x01, 0x0a, 0xff },
      message .. ": the request is the Fn-inversion read")
  end

  local broadcast = fn_dev()
  broadcast:queue_event(report(0x11, 0xff, 0x01, 0x00, { 0xff, 0, 0, 1 }))
  broadcast:queue_read(report(0x11, 0xff, 0x01, 0x0a, { 0xff, 0, 0, 1 }))
  h:assert(changed(broadcast:pump_events()), "an Fn-inversion broadcast reports a state change")
  only_fn_read(broadcast, "an Fn-inversion broadcast")

  local short = fn_dev()
  short:queue_event({ 0x10, 0xff, 0x01, 0x00, 0xff, 0, 0 })
  h:assert(not changed(short:pump_events()), "a short report on Fn inversion is not a broadcast")
  h:assert_eq(#short:writes(), 0, "a short report on Fn inversion reads nothing")

  local foreign = fn_dev()
  foreign:queue_event(report(0x11, 0xff, 0x01, 0x13, { 0xff, 0, 0, 1 }))
  foreign:queue_read(report(0x11, 0xff, 0x01, 0x0a, { 0xff, 0, 0, 1 }))
  h:assert(changed(foreign:pump_events()), "another application's Fn-inversion reply reports a state change")
  only_fn_read(foreign, "another application's Fn-inversion reply")

  local own = fn_dev()
  own:queue_event(report(0x11, 0xff, 0x01, 0x1a, { 0xff, 0, 0, 1 }))
  h:assert(not changed(own:pump_events()), "a late reply to our own request is dropped")
  h:assert_eq(#own:writes(), 0, "a late reply to our own request reads nothing")

  local rate = h:open({ pid = 0xc0de, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x80, 0x61 }),
    report(0x11, 0xff, 0x01, 0x1a, { 0, 0x09 }),
    report(0x11, 0xff, 0x01, 0x2a, { 3 }),
  } })
  h:assert(rate:initialize(), "report-rate broadcast fixture initializes")
  rate:clear()
  rate:queue_event(report(0x11, 0xff, 0x01, 0x20, { 0 }))
  h:assert(not changed(rate:pump_events()), "another report-rate function is not a broadcast")
  rate:queue_event(report(0x11, 0xff, 0x01, 0x00, { 0 }))
  rate:queue_read(report(0x11, 0xff, 0x01, 0x2a, { 0 }))
  h:assert(changed(rate:pump_events()), "a report-rate broadcast reports a state change")
  local rate_writes = rate:writes()
  h:assert_eq(#rate_writes, 1, "a report-rate broadcast sends one request")
  local rate_read = rate_writes[1] and rate_writes[1].data or {}
  h:assert_eq({ rate_read[4], rate_read[5] }, { 0x2a, 0 },
    "a report-rate broadcast re-reads the current rate")
  rate:poll_sensors()
  local selected
  for _, cap in ipairs(rate:serialize().capabilities or {}) do
    if cap.kind == "choice" then
      for _, control in ipairs(cap.data or {}) do
        if control.key == "report_rate" then selected = control.selected end
      end
    end
  end
  h:assert_eq(selected, 0, "the re-read report rate reaches the host")

  local logged = {}
  local original_log = log
  log = function(message) logged[#logged + 1] = message end
  local function battery_dev(statuses)
    local replies = {}
    for _, status in ipairs(statuses) do
      replies[#replies + 1] = wire_frame(0x11, 0xff, 0x01, 0x1a, { 50, 0, status })
    end
    return { match = {}, hidpp = { devnum = 0xff, features = { [0x1004] = 1 } }, transport = fake_transport(replies) }
  end
  local noisy = battery_dev({ 9, 9, 10 })
  for _ = 1, 3 do callbacks.get_batteries(noisy) end
  h:assert_eq(#logged, 2, "an unknown battery status is logged once per value")
  callbacks.get_batteries(battery_dev({ 9 }))
  h:assert_eq(#logged, 3, "each device logs its own unknown values")
  log = original_log
end

local function catch_all_tests(h)
  local callbacks = plugin()
  local function node(match, replies, refused)
    local ids = {}
    for _, id in ipairs(refused or {}) do ids[id] = true end
    match.vid = match.vid or 0x046d
    if match.vendor_wide == nil then match.vendor_wide = true end
    return { match = match, transport = fake_transport(replies, ids) }
  end
  local original_log, noise = log, {}
  log = function(message, level) if level ~= "trace" then noise[#noise + 1] = message end end
  local function final_rejection(result, message)
    h:assert_eq({ result.ok, result.retry }, { false, false }, message)
  end

  local silent = node({ pid = 0xc0de, usage_page = 0xff00, usage = 1 }, {})
  final_rejection(callbacks.initialize(silent), "a node that never answers ROOT is rejected for good")
  h:assert_eq(#silent.transport.written, 3, "the ROOT probe is tried three times, short")
  h:assert_eq(sent(silent.transport, 0x10, 0x00), 3, "every ROOT probe of an unknown node is short")
  h:assert_eq(silent.transport.reads, 12, "a node that never answered waits four read windows per attempt")

  local named_silent = node({ pid = 0xc095, usage_page = 0xff00, usage = 1, vendor_wide = false }, {})
  local named_off = callbacks.initialize(named_silent)
  h:assert(named_off.ok == false and named_off.retry == nil,
    "a silent node matched by its product ID is retried on the next scan")

  local dj_child = node({ pid = 0x4082, usage_page = 0xff00, usage = 1 }, {
    wire_frame(0x10, 0x02, 0x00, 0x0a, { 2 }),
    wire_frame(0x10, 0x02, 0x00, 0x0a, { 2 }),
    wire_frame(0x10, 0x02, 0x00, 0x0a, { 2 }),
  })
  final_rejection(callbacks.initialize(dj_child),
    "a node whose replies come back for a receiver slot is not a direct device")
  h:assert_eq({ #dj_child.transport.written, dj_child.transport.reads }, { 1, 1 },
    "the first reply from a receiver slot ends the probe")

  local slot_error = node({ pid = 0x4082, usage_page = 0xff00, usage = 1 }, {
    wire_frame(0x10, 0x02, 0x8f, 0x00, { 0x0a, 0x09 }),
  })
  final_rejection(callbacks.initialize(slot_error),
    "an error reply from a receiver slot to the probe is not a direct device")
  h:assert_eq(#slot_error.transport.written, 1, "an error reply from a receiver slot ends the probe")

  local stranger = node({ pid = 0x4082, usage_page = 0xff00, usage = 1 }, joined({
    wire_frame(0x10, 0x02, 0x00, 0x1a, { 2 }),
    wire_frame(0x10, 0xff, 0x00, 0x0a, { 1 }) }, feature_table(0xff, 1, { 0x0001, 0x1d4b })))
  h:assert(callbacks.initialize(stranger).ok, "a slot report that does not answer the probe is only deferred")
  h:assert_eq(#stranger.transport.deferred, 1, "the unrelated slot report reaches the event path")

  local typing = node({ pid = 0xb023, usage_page = 0xff00, usage = 1 }, joined({
    string.char(0x02, 0x01, 0x00, 0x0a, 0x02, 0, 0, 0),
    wire_frame(0x10, 0xff, 0x00, 0x0a, { 1 }) }, feature_table(0xff, 1, { 0x0001, 0x1d4b })))
  h:assert(callbacks.initialize(typing).ok, "a mouse input report during the probe is not taken as a reply")
  h:assert_eq(callbacks.event_source({ transport = "hid", report = string.char(0x02, 0x01, 0x00, 0x00, 0x02, 0, 0, 0) }),
    false, "a mouse input report is not routed to a receiver slot")
  h:assert_eq(callbacks.event_source({ transport = "hid", report = string.char(0x10, 0x01, 0x00, 0x00) }),
    false, "a short report shorter than seven bytes is not HID++")

  local bluetooth = node({ pid = 0xb023, usage_page = 0xff00, usage = 1 }, {
    wire_frame(0x10, 0x00, 0x00, 0x0a, { 1 }),
    wire_frame(0x11, 0x00, 0x01, 0x0a, { 2 }),
    wire_frame(0x11, 0x00, 0x01, 0x1a, { 0x00, 0x01 }),
    wire_frame(0x11, 0x00, 0x01, 0x1a, { 0x10, 0x04 }) })
  h:assert(callbacks.initialize(bluetooth).ok, "a direct device answering with device number 0x00 initializes")
  h:assert_eq(#bluetooth.transport.written, 4, "replies at device number 0x00 answer each request once")
  h:assert_eq(bluetooth.transport.written[1][2], 0xff, "requests still go to device number 0xff")
  bluetooth.transport.replies = { wire_frame(0x11, 0x00, 0x02, 0x1a, { 64, 0, 0 }) }
  h:assert_eq(callbacks.get_batteries(bluetooth)[1].level, 64, "a later reply at device number 0x00 is accepted")
  h:assert_eq(callbacks.event_source({ transport = "hid", report = wire_frame(0x11, 0x00, 0x02, 0x00, { 50 }) }), 0,
    "a broadcast at device number 0x00 goes to the device that read it")
  local announcing = node({ pid = 0xb023, usage_page = 0xff00, usage = 1 }, joined(
    { wire_frame(0x10, 0x00, 0x00, 0x0a, { 1 }) }, feature_table(0x00, 1, { 0x0001, 0x1000 })))
  h:assert(callbacks.initialize(announcing).ok, "a device announcing at device number 0x00 initializes")
  announcing.transport.replies, announcing.transport.written = { wire_frame(0x11, 0x00, 0x02, 0x0a, { 40, 0, 0 }) }, {}
  local announced = hid_event(callbacks, announcing, wire_frame(0x11, 0x00, 0x02, 0x00, { 40, 0, 0 }))
  h:assert(announced and announced.state_changed, "a broadcast at device number 0x00 is the device's own")

  local receiver_like = node({ pid = 0xc0df, usage_page = 0xff00, usage = 1 }, {
    wire_frame(0x10, 0xff, 0x8f, 0x00, { 0x0a, 0x01 }),
  })
  final_rejection(callbacks.initialize(receiver_like),
    "a HID++ 1.0 answer to the ROOT probe is not a HID++ 2.0 device")

  local no_reports = node({ pid = 0xc0de }, {}, { 0x10, 0x11 })
  final_rejection(callbacks.initialize(no_reports), "a node refusing both HID++ reports is rejected for good")

  local headset_off = node({ pid = 0x0aff, usage_page = 0xff43, usage = 0x0202 }, {}, { 0x11 })
  local off = callbacks.initialize(headset_off)
  h:assert(off.ok == false and off.retry == nil, "a long-only collection refusing writes is retried later")

  local firmware_only = node({ pid = 0xc0de, usage_page = 0xff43, usage = 0x0202 }, joined(
    { wire_frame(0x11, 0xff, 0x00, 0x0a, { 1 }) }, feature_table(0xff, 1, { 0x0001, 0x00d0 })))
  final_rejection(callbacks.initialize(firmware_only), "a HID++ node with no supported feature is rejected for good")

  local unknown_mouse = node({ pid = 0xc0de, usage_page = 0xff00, usage = 1 }, joined(
    { wire_frame(0x10, 0xff, 0x00, 0x0a, { 1 }) },
    feature_table(0xff, 1, { 0x0001, 0x0005, 0x1004, 0x2201, 0x1b04, 0x8060, 0x1d4b }),
    { wire_frame(0x11, 0xff, 2, 0x0a, { 5 }), wire_frame(0x11, 0xff, 2, 0x1a, { string.byte("M Pro", 1, 5) }),
      wire_frame(0x11, 0xff, 2, 0x2a, { 3 }),
      wire_frame(0x11, 0xff, 4, 0x1a, { 0, 0x01, 0x90, 0x03, 0x20 }),
      wire_frame(0x11, 0xff, 4, 0x2a, { 0, 0x03, 0x20 }),
      wire_frame(0x11, 0xff, 5, 0x0a, { 1 }),
      wire_frame(0x11, 0xff, 5, 0x1a, { 0x00, 0x53, 0x00, 0x53, 0x20, 0, 0 }),
      wire_frame(0x11, 0xff, 6, 0x0a, { 0x0f }),
      wire_frame(0x11, 0xff, 6, 0x1a, { 1 }) }))
  local mouse = callbacks.initialize(unknown_mouse)
  h:assert(mouse.ok, "an unknown product with a HID++ 2.0 feature table initializes")
  h:assert_eq(mouse.model, "M Pro", "the unknown product is named by the device")
  h:assert_eq(mouse.device_type, "mouse", "the unknown product's type comes from the device")
  h:assert_eq(mouse.capabilities, { "dpi", "key_remap", "battery", "connection", "controls" },
    "an unknown product gets every capability its features imply")

  local two_slots = node({ pid = 0xc534, usage_page = 0xff00, usage = 1, vendor_wide = false },
    { wire_frame(0x10, 0xff, 0x81, 0x00, { 0, 0x09, 0 }) })
  h:assert(callbacks.initialize(two_slots).ok, "the two-slot Nano receiver initializes")
  two_slots.transport.written = {}
  callbacks.enumerate_controllers(two_slots)
  local probed = {}
  for _, w in ipairs(two_slots.transport.written) do
    if w[3] == 0x83 and w[5] >= 0x20 and w[5] < 0x30 then probed[#probed + 1] = w[5] end
  end
  h:assert_eq(probed, { 0x20, 0x21 }, "a receiver withholding its slot count is scanned to its product's capacity")
  h:assert_eq(noise, {}, "rejecting nodes that are not HID++ 2.0 devices logs nothing above trace")
  log = original_log
end

local function identity_tests(h)
  local original_log, logged = log, {}
  log = function(message, level) if level ~= "trace" then logged[#logged + 1] = message end end
  local function chunked_name(devnum, index, name, echo)
    local out = { wire_frame(0x11, devnum, index, 0x0a, { #name }) }
    local chunk = { name:byte(1, #name) }
    if echo then table.insert(chunk, 1, 0) end
    out[#out + 1] = wire_frame(0x11, devnum, index, 0x1a, chunk)
    return out
  end
  local function info(unit)
    return { 1, unit[1], unit[2], unit[3], unit[4], 0, 0x0a, 0x40, 0x82, 0xb0, 0x23, 0, 0, 0, 0x01 }
  end

  local callbacks = plugin()
  local both = { match = { vid = 0x046d, pid = 0xc0de, usage_page = 0xff00, usage = 1 }, transport = fake_transport(joined(
    { wire_frame(0x10, 0xff, 0x00, 0x0a, { 1 }) },
    feature_table(0xff, 1, { 0x0001, 0x0003, 0x0005, 0x0007, 0x1d4b }),
    chunked_name(0xff, 3, "MX Keys S"),
    { wire_frame(0x11, 0xff, 3, 0x2a, { 0 }),
      wire_frame(0x11, 0xff, 2, 0x0a, info({ 0xaa, 0xbb, 0xcc, 0xdd })) })) }
  local named = callbacks.initialize(both)
  h:assert_eq(named.model, "MX Keys S", "the marketing name from 0x0005 wins over the friendly name")
  h:assert_eq(sent(both.transport, nil, 4), 0, "the friendly name is not read when 0x0005 names the device")
  h:assert_eq(named.device_type, "keyboard", "0x0005 device type 0 is a keyboard")
  h:assert_eq(both.hidpp.unit_id, "AABBCCDD", "the unit ID comes from 0x0003")
  local last = both.transport.written[#both.transport.written]
  h:assert_eq({ last[3], last[4] }, { 2, 0x0a }, "identification ends with getDeviceInfo, no serial request")

  local friendly = { match = { vid = 0x046d, pid = 0xc0de }, transport = fake_transport(joined(
    { wire_frame(0x10, 0xff, 0x00, 0x0a, { 1 }) },
    feature_table(0xff, 1, { 0x0001, 0x0007, 0x1d4b }),
    chunked_name(0xff, 2, "Desk Mouse", true))) }
  local friendly_result = plugin().initialize(friendly)
  h:assert_eq(friendly_result.model, "Desk Mouse", "a device without 0x0005 is named from 0x0007")
  h:assert_eq(friendly_result.device_type, nil, "a device without 0x0005 keeps its manifest type")

  local odd = { match = { vid = 0x046d, pid = 0xc0de }, transport = fake_transport(joined(
    { wire_frame(0x10, 0xff, 0x00, 0x0a, { 1 }) },
    feature_table(0xff, 1, { 0x0001, 0x0005, 0x1d4b }),
    chunked_name(0xff, 2, "Gadget"),
    { wire_frame(0x11, 0xff, 2, 0x2a, { 0x40 }) })) }
  local before = #logged
  h:assert_eq(plugin().initialize(odd).device_type, nil, "an unknown device type is not guessed")
  h:assert_eq(#logged, before + 1, "an unknown device type is logged")

  local cache = plugin()
  local function child(replies) return { match = { key = "1" }, transport = fake_transport(replies) } end
  local ping = wire_frame(0x10, 0x01, 0x00, 0x1a, { 4, 5, 0x5a })
  local first = child(joined({ ping, wire_frame(0x10, 0x01, 0x00, 0x0a, { 1 }) },
    feature_table(0x01, 1, { 0x0001, 0x0003 }),
    { wire_frame(0x11, 0x01, 2, 0x0a, info({ 0xaa, 0xbb, 0xcc, 0xdd })) }))
  h:assert(cache.initialize(first).ok, "a child initializes with a full walk")
  local again = child({ ping, wire_frame(0x10, 0x01, 0x00, 0x0a, { 2 }),
    wire_frame(0x11, 0x01, 2, 0x0a, info({ 0xaa, 0xbb, 0xcc, 0xdd })) })
  h:assert(cache.initialize(again).ok, "a known child initializes from the cached feature table")
  h:assert_eq(#again.transport.written, 3, "a known child costs a ping, one ROOT lookup and one 0x0003 read")
  h:assert_eq(sent(again.transport, nil, 1), 0, "a known child's feature table is not walked again")
  h:assert_eq(again.hidpp.features[0x0003], 2, "the cached table is the one the walk found")
  local other = child(joined({ ping, wire_frame(0x10, 0x01, 0x00, 0x0a, { 2 }),
    wire_frame(0x11, 0x01, 2, 0x0a, info({ 0x11, 0x22, 0x33, 0x44 })),
    wire_frame(0x10, 0x01, 0x00, 0x0a, { 1 }) },
    feature_table(0x01, 1, { 0x0001, 0x0003 }),
    { wire_frame(0x11, 0x01, 2, 0x0a, info({ 0x11, 0x22, 0x33, 0x44 })) }))
  h:assert(cache.initialize(other).ok, "another unit initializes")
  h:assert_eq(sent(other.transport, nil, 1, 0x1a), 2, "another unit in the same slot is walked")

  local budgets = plugin()
  local direct = { match = { vid = 0x046d, pid = 0xc0de }, transport = fake_transport(quiet(joined(
    { wire_frame(0x10, 0xff, 0x00, 0x0a, { 1 }), gap(19) }, feature_table(0xff, 1, { 0x0001, 0x1d4b })), "")) }
  h:assert(budgets.initialize(direct).ok, "a direct device that has answered waits 20 read windows")
  h:assert_eq(sent(direct.transport, nil, 1, 0x0a), 1, "an answered direct device does not repeat within 20 windows")
  local cold = { match = { vid = 0x046d, pid = 0xc0de }, transport = fake_transport(quiet(joined(
    { gap(4), wire_frame(0x10, 0xff, 0x00, 0x0a, { 1 }) }, feature_table(0xff, 1, { 0x0001, 0x1d4b })), "")) }
  h:assert(budgets.initialize(cold).ok, "a direct device answering its repeated ROOT probe initializes")
  h:assert_eq({ sent(cold.transport, nil, 0), cold.transport.reads }, { 2, 8 },
    "a direct device that never answered repeats its probe after four read windows")
  local relayed = child(quiet(joined({ gap(4), ping, wire_frame(0x10, 0x01, 0x00, 0x0a, { 1 }) },
    feature_table(0x01, 1, { 0x0001, 0x1d4b })), ""))
  h:assert(budgets.initialize(relayed).ok, "a slow receiver child still initializes")
  h:assert_eq(sent(relayed.transport, nil, 0, 0x1a), 2, "a receiver child repeats after four empty windows")

  local clock, real_clock = 0, halod.monotonic_ms
  halod.monotonic_ms = function() clock = clock + 1000; return clock end
  local slow = {}
  for i = 1, 12 do
    local code = i == 1 and 0x1d4b or 0x3000 + i
    slow[#slow + 1] = ""
    slow[#slow + 1] = ""
    slow[#slow + 1] = wire_frame(0x11, 0xff, 1, 0x1a, { code >> 8, code & 0xff })
  end
  local crawling = { match = { vid = 0x046d, pid = 0xc0de }, transport = fake_transport(joined(
    { wire_frame(0x10, 0xff, 0x00, 0x0a, { 1 }), wire_frame(0x11, 0xff, 1, 0x0a, { 12 }) }, slow)) }
  local crawled = budgets.initialize(crawling)
  halod.monotonic_ms = real_clock
  h:assert(crawled.ok == false and crawled.retry == nil, "a probe that outlasts 25 s is abandoned and retried later")
  h:assert(sent(crawling.transport, nil, 1, 0x1a) < 12, "the abandoned probe stops walking")
  log = original_log
end

local function generic_path_tests(h)
  local frame = direct_frame
  local function walk(codes)
    return joined({ wire_frame(0x10, 0xff, 0x00, 0x0a, { 1 }) }, feature_table(0xff, 1, codes))
  end
  local function sector(index, bytes_)
    local out = {}
    for offset = 1, #bytes_, 16 do out[#out + 1] = frame(index, 0x5a, { table.unpack(bytes_, offset, offset + 15) }) end
    return out
  end
  local function onboard(index, bindings)
    local directory, profile = {}, {}
    for i = 1, 256 do directory[i], profile[i] = 0xff, 0xff end
    directory[1], directory[2], directory[3], directory[4] = 0, 1, 1, 0
    profile[1], profile[2], profile[3] = 0, 1, 0
    for i, dpi in ipairs({ 400, 800, 1600, 3200 }) do
      profile[2 + 2 * i], profile[3 + 2 * i] = dpi & 0xff, dpi >> 8
    end
    for slot, binding in pairs(bindings) do
      for k = 1, 4 do profile[32 + 4 * slot + k] = binding[k] end
    end
    for i = 209, 252 do profile[i] = 0 end
    return joined({ frame(index, 0x0a, { 1, 1, 0, 1, 1, 0, 2, 0x01, 0x00 }), frame(index, 0x2a, { 1 }) },
      sector(index, directory), { frame(index, 0x4a, { 0, 1 }) }, sector(index, profile))
  end
  local function mouse(code) return { 0x80, 0x01, 0, code } end
  local function special(code) return { 0x90, code, 0, 0 } end
  local function bitmap(ids, page)
    local bits = {}
    for i = 1, 14 do bits[i] = 0 end
    for _, id in ipairs(ids) do
      local bit = id - page * 112
      if bit >= 0 and bit < 112 then bits[bit // 8 + 1] = bits[bit // 8 + 1] | (1 << (bit % 8)) end
    end
    return { 0, page, table.unpack(bits) }
  end
  local function per_key(index, ids)
    return { frame(index, 0x0a, bitmap(ids, 0)), frame(index, 0x0a, bitmap(ids, 1)), frame(index, 0x0a, bitmap(ids, 2)) }
  end
  local function range(first, last, into)
    into = into or {}
    for id = first, last do into[#into + 1] = id end
    return into
  end
  local spy_table = frame(3, 0x3a, { 1, 2, 3, 4, 0, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 })

  local tkl_ids = range(97, 111, range(1, 79))
  for _, id in ipairs({ 150, 152, 153, 154, 155 }) do tkl_ids[#tkl_ids + 1] = id end
  local full_ids = range(1, 111)
  for _, id in ipairs({ 153, 155, 156, 157, 158, 180, 181, 182, 183, 184, 185, 186, 187, 188, 210 }) do
    full_ids[#full_ids + 1] = id
  end
  local g560 = {}
  for _, r in ipairs(g560_reads()) do g560[#g560 + 1] = string.char(table.unpack(r)) end

  local models = {
    { name = "G502 X Plus", pid = 0xc095, replies = joined(walk({ 0x0001, 0x8100, 0x8110, 0x8071, 0x8081 }),
      onboard(2, { [0] = mouse(1), mouse(2), mouse(4), mouse(8), special(0x07), mouse(0x10), special(0x01),
        special(0x02), special(0x0a), special(0x03), special(0x04) }),
      { frame(3, 0x0a, { 11 }), spy_table,
        frame(4, 0x0a, { 0, 0, 1 }), frame(4, 0x0a, { 0, 0, 0, 1, 1 }), frame(4, 0x0a, { 0, 0, 0, 1 }) },
      per_key(5, range(1, 8)), { frame(4, 0x5a, {}) }) },
    { name = "G502 Hero", pid = 0xc08b, replies = joined(walk({ 0x0001, 0x8100, 0x8110 }),
      onboard(2, { [0] = mouse(1), mouse(2), mouse(4), mouse(8), mouse(0x10), special(0x07), special(0x04),
        special(0x03), special(0x0a) }),
      { frame(3, 0x0a, { 9 }), spy_table }) },
    { name = "PRO X TKL", pid = 0xc352, replies = joined(walk({ 0x0001, 0x8010, 0x8081, 0x4540 }),
      { frame(2, 0x0a, { 6 }) }, per_key(3, tkl_ids), { frame(4, 0x0a, { 1 }) }) },
    { name = "G915 X", pid = 0xc356, replies = joined(walk({ 0x0001, 0x1b05, 0x1b10, 0x8081, 0x4540 }),
      { frame(3, 0x0a, { 3 }), frame(3, 0x1a, { 0x01, 0x22, 0x01, 0x8f, 0x00, 0xe5 }) },
      per_key(4, full_ids), { frame(5, 0x0a, { 1 }) }) },
    { name = "G560", pid = 0x0a78, usage_page = 0xff43, usage = 0x0202, replies = g560 },
  }

  local function remap_cids(result)
    local out = {}
    for _, variant in ipairs({ "ansi", "iso" }) do
      for _, key in ipairs(result.keyboard and result.keyboard[variant].keys or {}) do
        if key.remap_cid then out[variant .. ":" .. (key.key or key.led_id)] = key.remap_cid end
      end
    end
    return out
  end
  local function labels(result)
    local out = {}
    for _, button in ipairs(result.key_remap and result.key_remap.buttons or {}) do out[button.cid] = button.label end
    return out
  end
  local function defaults(result)
    local out = {}
    for _, mapping in ipairs(result.key_remap and result.key_remap.default_mappings or {}) do
      out[mapping.cid] = mapping.base.type .. ":" .. tostring(mapping.base.direction or mapping.base.dpi)
    end
    return out
  end

  local original_log = log
  log = function() end
  local results, devs, callbacks_of = {}, {}, {}
  for _, model in ipairs(models) do
    local dev = { match = { vid = 0x046d, pid = model.pid, usage_page = model.usage_page or 0xff00, usage = model.usage or 1,
      vendor_wide = true }, transport = fake_transport({ table.unpack(model.replies) }) }
    local callbacks = plugin()
    local result = callbacks.initialize(dev)
    h:assert(result.ok, model.name .. " initializes from its feature table")
    results[model.name], devs[model.name], callbacks_of[model.name] = result, dev, callbacks
  end
  local x = results["G502 X Plus"]
  h:assert_eq(x.capabilities, { "onboard_profiles", "lighting", "key_remap", "controls" },
    "G502 X Plus: every capability comes from the device")
  h:assert_eq(labels(x), { [1] = "Profile Cycle", [2] = "DPI Up", [3] = "DPI Down", [9] = "Left Click",
    [10] = "Right Click", [11] = "Middle Click", [12] = "Back", [13] = "DPI Shift", [14] = "Button 6",
    [15] = "Wheel Left", [16] = "Wheel Right" }, "G502 X Plus: buttons are named from the onboard profile's bindings")
  h:assert_eq(defaults(x), { [2] = "dpi_cycle:up", [3] = "dpi_cycle:down", [13] = "momentary_dpi:400" },
    "G502 X Plus: default actions come from the onboard profile")
  local hero = results["G502 Hero"]
  h:assert_eq(defaults(hero), { [14] = "momentary_dpi:400", [15] = "dpi_cycle:down", [16] = "dpi_cycle:up" },
    "G502 Hero: default actions come from the onboard profile")
  local tkl = remap_cids(results["PRO X TKL"])
  h:assert_eq({ tkl["ansi:f1"], tkl["ansi:f6"], tkl["ansi:f7"], tkl["iso:f3"] }, { 1, 6, nil, 3 },
    "PRO X TKL: G-keys without LEDs of their own are bound to the F-row")
  local g915 = remap_cids(results["G915 X"])
  h:assert_eq({ g915["ansi:a"], g915["ansi:180"], g915["ansi:155"], g915["ansi:181"] }, { 0x0122, 0x018f, 0x00e5, nil },
    "G915 X: keys, G-keys and media keys are bound through their control ids")
  local g560, g560_dev, g560_callbacks = results["G560"], devs["G560"], callbacks_of["G560"]
  local presets = {}
  for _, preset in ipairs(g560_callbacks.get_equalizer(g560_dev).presets) do presets[#presets + 1] = preset.id end
  h:assert_eq(presets, { "custom", "flat", "fps", "moba", "bass_boost", "cinematic", "communications" },
    "G560: the presets follow from its ten band frequencies")
  h:assert_eq(#g560.channels, 4, "G560: four lighting zones from the device")
  g560_dev.transport.written, g560_dev.transport.replies = {}, { frame(8, 0x2a, {}) }
  g560_callbacks.set_range(g560_dev, "brightness", 60)
  h:assert_eq({ table.unpack(g560_dev.transport.written[1], 3, 6) }, { 8, 0x2a, 0, 50 },
    "G560: brightness snaps to the levels its firmware accepts")
  local zones = { match = { vid = 0x046d, pid = 0xc0de, usage_page = 0xff00, usage = 1 }, transport = fake_transport(joined(
    walk({ 0x0001, 0x8071 }),
    { frame(2, 0x0a, { 0, 0, 2 }),
      frame(2, 0x0a, { 0, 0, 0, 2, 1 }), frame(2, 0x0a, { 0, 0, 0, 1 }),
      frame(2, 0x0a, { 1, 0, 0, 1, 1 }), frame(2, 0x0a, { 1, 0, 0, 1 }),
      frame(2, 0x5a, {}) })) }
  local zone_result = plugin().initialize(zones)
  h:assert_eq({ zone_result.channels[1].name, zone_result.channels[2].name }, { "Logo", "Primary" },
    "RGB_EFFECTS zones are named from their location")
  log = original_log
end

local function hidpp10_child_tests(h)
  local callbacks = plugin()
  local original_log = log
  log = function() end
  local function child(replies)
    return { match = { index = 2, key = "2", name = "Logitech M510", kind = 2 }, transport = fake_transport(replies) }
  end
  local ROOT_REFUSED = wire_frame(0x10, 0x02, 0x8f, 0x00, { 0x1a, 0x01 })
  local function absent(register) return wire_frame(0x10, 0x02, 0x8f, 0x81, { register, 0x02 }) end
  local function register(address, data) return wire_frame(0x10, 0x02, 0x81, address, data) end

  local m510 = child({ ROOT_REFUSED, absent(0x0d), register(0x07, { 5, 0, 0 }) })
  local ok, result = pcall(callbacks.initialize, m510)
  h:assert(ok, "a HID++ 1.0 child initializes without error")
  h:assert_eq({ result.ok, result.model, result.device_type, result.capabilities },
    { true, "Logitech M510", "mouse", { "battery", "connection" } },
    "a HID++ 1.0 child takes its name and kind from the receiver's pairing record")
  h:assert_eq({ m510.transport.written[2], m510.transport.written[3] },
    { { 0x10, 0x02, 0x81, 0x0d, 0, 0, 0 }, { 0x10, 0x02, 0x81, 0x07, 0, 0, 0 } },
    "the charge register is probed before the status register")
  h:assert_eq(#m510.transport.written, 3, "a HID++ 1.0 child gets no HID++ 2.0 feature walk")

  local plain = child({ ROOT_REFUSED, absent(0x0d), absent(0x07) })
  local plain_result = callbacks.initialize(plain)
  h:assert_eq(plain_result.capabilities, { "connection" }, "a HID++ 1.0 child without battery registers has no battery")
  h:assert_eq(callbacks.get_batteries(plain), {}, "a HID++ 1.0 child without battery registers reports none")

  local asleep = child({ wire_frame(0x10, 0x02, 0x8f, 0x00, { 0x1a, 0x09 }) })
  h:assert_eq(callbacks.initialize(asleep).ok, false, "the receiver answering for a sleeping slot is not a HID++ 1.0 device")

  local cases = {
    { 0x0d, { 75, 0, 0x30 }, { 75, "discharging" } },
    { 0x0d, { 10, 0, 0x5f }, { 10, "charging" } },
    { 0x0d, { 100, 0, 0x90 }, { 100, "full" } },
    { 0x0d, { 101, 0, 0x30 }, nil },
    { 0x07, { 7, 0, 0 }, { 100, "discharging" } },
    { 0x07, { 5, 0, 0 }, { 50, "discharging" } },
    { 0x07, { 3, 0x21, 0 }, { 20, "charging" } },
    { 0x07, { 1, 0x25, 0 }, { 5, "charging" } },
    { 0x07, { 0, 0, 0 }, { 0, "discharging" } },
    { 0x07, { 5, 0x23, 0 }, { 50, "charging" } },
    { 0x07, { 7, 0x22, 0 }, { 100, "full" } },
    { 0x07, { 0, 0x22, 0 }, { 100, "full" } },
    { 0x07, { 0, 0x21, 0 }, nil },
    { 0x07, { 2, 0, 0 }, nil },
  }
  for _, case in ipairs(cases) do
    local reg, data, expected = case[1], case[2], case[3]
    m510.hidpp10.battery = reg
    m510.transport.replies = { register(reg, data) }
    m510.transport.written = {}
    local batteries = callbacks.get_batteries(m510)
    local reading = batteries[1] and { batteries[1].level, batteries[1].status } or nil
    h:assert_eq(reading, expected,
      string.format("register 0x%02x reading %02x %02x %02x decodes", reg, data[1], data[2], data[3]))
    h:assert_eq(m510.transport.written[1], { 0x10, 0x02, 0x81, reg, 0, 0, 0 }, "the battery register is read short")
  end
  log = original_log
end

local function bolt_tests(h)
  local callbacks = plugin()
  local original_log = log
  log = function() end
  local function bolt(replies)
    return { match = { pid = 0xc548 }, transport = fake_transport(replies),
      receiver = { name = "Logi Bolt Receiver", protocol = "bolt", max_slots = 6 } }
  end
  local function info(sub, data)
    local out = { sub }
    for _, b in ipairs(data) do out[#out + 1] = b end
    return wire_frame(0x11, 0xff, 0x83, 0xb5, out)
  end
  local EMPTY = wire_frame(0x10, 0xff, 0x8f, 0x83, { 0xb5, 0x02 })
  local listed = bolt({
    EMPTY,
    info(0x52, { 0x42, 0x0b, 0x40, 0x12, 0x34, 0x56, 0x78 }),
    info(0x62, joined({ 0x01, 14 }, chars("MX Anywhere 3"))),
    info(0x62, joined({ 0x02 }, chars("S"))),
    info(0x53, { 0x01, 0x34, 0x12, 0, 0, 0, 0 }),
    info(0x63, joined({ 0x01, 4 }, chars("Keys"))),
    info(0x54, { 0x02, 0x0b, 0x40, 0x12, 0x34, 0x56, 0x78 }),
    info(0x64, joined({ 0x01, 13 }, chars("MX Anywhere 3"))),
    EMPTY, EMPTY,
  })
  local children = callbacks.enumerate_controllers(listed)
  local summary = {}
  for _, c in ipairs(children) do
    summary[#summary + 1] = { c.index, c.id, c.name, c.device_type, c.serial, c.extra.wpid }
  end
  h:assert_eq(summary, {
    { 4, "logitech-12345678", "Logitech MX Anywhere 3", "mouse", "12345678", 0x400b },
    { 3, "logitech_1234_3", "Logitech Keys", "keyboard", nil, 0x1234 },
  }, "Bolt slots are read 1-6, empty slots skipped, a zero unit ID unidentified, a re-paired unit folded to its online slot")
  local requested = {}
  for _, w in ipairs(listed.transport.written) do requested[#requested + 1] = string.format("%02x%02x", w[5], w[6]) end
  h:assert_eq(requested, { "5100", "5200", "6201", "6202", "5300", "6301", "5400", "6401", "5500", "5600" },
    "each slot's record is read before its codename, the second name chunk only for a long name")
  h:assert_eq(listed.transport.written[2], { 0x10, 0xff, 0x83, 0xb5, 0x52, 0, 0 }, "a slot record read is a short request")
  h:assert_eq({ listed.slot_online[2], listed.slot_online[3], listed.slot_online[4] }, { false, true, true },
    "a slot never announced takes its link state from its pairing record")

  local unpaired = bolt({ wire_frame(0x11, 0xff, 0x82, 0xc1, {}) })
  unpaired.pairing_children = { { index = 2, id = "logitech-12345678", name = "Logitech MX Anywhere 3S" } }
  callbacks.unpair(unpaired, 2)
  h:assert_eq(unpaired.transport.written[1], joined({ 0x11, 0xff, 0x82, 0xc1, 0x03, 0x02 }, { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }),
    "a Bolt unpair is a long pairing-register write naming the slot")
  h:assert_eq(#callbacks.pairing_status(unpaired).slots, 0, "an acknowledged Bolt unpair removes the child")

  local ACK_FLAGS = wire_frame(0x10, 0xff, 0x80, 0x00, {})
  local ACK_DISCOVERY = wire_frame(0x10, 0xff, 0x80, 0xc0, {})
  local function started()
    local dev = bolt({ wire_frame(0x10, 0xff, 0x81, 0x00, { 0x00, 0x01, 0x00 }), ACK_FLAGS, ACK_DISCOVERY })
    callbacks.start_pairing(dev, 30)
    dev.transport.written = {}
    return dev
  end
  local function event(dev, frame) return hid_event(callbacks, dev, frame) end

  local clock, real_clock = 0, halod.monotonic_ms
  halod.monotonic_ms = function() return clock end
  local expiring = started()
  clock = 89999
  h:assert_eq(callbacks.pairing_status(expiring).state, "discovering", "a session runs for 90 seconds")
  expiring.transport.replies = { ACK_DISCOVERY, ACK_FLAGS }
  clock = 90000
  local expired = callbacks.pairing_status(expiring)
  h:assert_eq({ expired.state, expired.error }, { "error", "pairing timed out" }, "a session left for 90 seconds times out")
  h:assert_eq(expiring.transport.written, { { 0x10, 0xff, 0x80, 0xc0, 30, 0x02, 0 }, { 0x10, 0xff, 0x80, 0x00, 0x00, 0x01, 0x00 } },
    "a timed-out discovery is cancelled and the original notification flags restored")
  local evented = started()
  clock = 180000
  h:assert(event(evented, wire_frame(0x11, 0xff, 0x4f, 0x01, {})).state_changed, "an event after the deadline reports the timeout")
  h:assert_eq(evented.pairing_state, "error", "an event after the deadline ends the session")
  halod.monotonic_ms = real_clock

  local failing = started()
  failing.transport.replies = { ACK_DISCOVERY, ACK_FLAGS }
  local failed = event(failing, wire_frame(0x11, 0xff, 0x53, 0x00, { 0x01 }))
  h:assert(failed.state_changed, "a discovery error refreshes the status")
  h:assert_eq(callbacks.pairing_status(failing).error, "the device did not answer in time", "a discovery error is reported")
  h:assert_eq(#failing.transport.written, 2, "a discovery error cancels discovery and restores the flags")

  local refused = bolt({ wire_frame(0x10, 0xff, 0x81, 0x00, { 0x00, 0x01, 0x00 }), ACK_FLAGS,
    wire_frame(0x10, 0xff, 0x8f, 0x80, { 0xc0, 0x07 }), ACK_DISCOVERY, ACK_FLAGS })
  h:assert(not pcall(callbacks.start_pairing, refused, 120), "a refused discovery fails to start")
  h:assert_eq(refused.transport.written[3], { 0x10, 0xff, 0x80, 0xc0, 60, 0x01, 0 }, "the discovery window is capped at 60 seconds")
  h:assert_eq(refused.transport.written[5], { 0x10, 0xff, 0x80, 0x00, 0x00, 0x01, 0x00 },
    "a refused discovery restores the original notification flags")
  h:assert_eq(callbacks.pairing_status(refused).state, "error", "a refused discovery reports an error")
  log = original_log
end

local function bolt_session_tests(h)
  local function event_frame(sub, address, data) return report(0x11, 0xff, sub, address, data) end
  local function details(counter, kind, auth, address)
    return event_frame(0x4f, counter & 0xff, joined({ counter >> 8, 0x00, 0x00, kind, 0xcd, 0xab }, address, { 0, 0, auth }))
  end
  local function name(counter, text)
    return event_frame(0x4f, counter & 0xff, joined({ counter >> 8, 0x01, #text }, chars(text)))
  end
  local KEYS, MOUSE = { 0xa1, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6 }, { 0xb1, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6 }
  local function receiver()
    local rx = h:open({ pid = 0xc548, reads = {
      report(0x10, 0xff, 0x81, 0x00, { 0x00, 0x09, 0x00 }),
      report(0x10, 0x01, 0x41, 0x10, { 0x02, 0x0b, 0x40 }),
      report(0x10, 0xff, 0x80, 0x02, {}),
    } })
    h:assert(rx:initialize(), "a Bolt receiver initializes")
    h:assert_eq(#rx:writes(), 2, "a Bolt receiver reads its flags and asks for announcements, nothing else")
    rx:clear()
    return rx
  end
  local function start(rx)
    rx:queue_read(report(0x10, 0xff, 0x81, 0x00, { 0x00, 0x01, 0x00 }))
    rx:queue_read(report(0x10, 0xff, 0x80, 0x00, {}))
    rx:queue_read(report(0x10, 0xff, 0x80, 0xc0, {}))
    rx:start_pairing(30)
  end
  local function data(rx)
    local out = {}
    for _, w in ipairs(rx:writes()) do out[#out + 1] = w.data end
    return out
  end
  local function long(...)
    local out = joined(...)
    while #out < 20 do out[#out + 1] = 0 end
    return out
  end
  local function pump(rx, ...)
    for _, frame in ipairs({ ... }) do rx:queue_event(frame) end
    local changed = false
    for _, outcome in ipairs(rx:pump_events()) do changed = changed or outcome.state_changed end
    return changed
  end
  local RESTORE = { 0x10, 0xff, 0x80, 0x00, 0x00, 0x01, 0x00 }

  local rx = receiver()
  start(rx)
  h:assert_eq(data(rx), {
    { 0x10, 0xff, 0x81, 0x00, 0, 0, 0 },
    { 0x10, 0xff, 0x80, 0x00, 0x00, 0x09, 0x00 },
    { 0x10, 0xff, 0x80, 0xc0, 30, 0x01, 0x00 },
  }, "pairing reads the flags, adds wireless and software-present, then opens discovery")
  local opened = rx:pairing_status()
  h:assert_eq({ opened.state, opened.candidates }, { "discovering", nil }, "an open discovery lists nothing yet")
  h:assert(not pump(rx, details(0x001a, 0x01, 0x01, KEYS)), "a lone details frame is no candidate")
  h:assert(pump(rx, name(0x001a, "MX Keys S")), "the second frame of a discovered device refreshes the status")
  h:assert(pump(rx, name(0x0207, "M650"), details(0x0207, 0x02, 0x00, MOUSE)), "frames arrive in either order")
  h:assert(not pump(rx, details(0x0300, 0x01, 0x01, KEYS), name(0x0300, "MX Keys S")),
    "a device discovered again is listed once")
  h:assert_eq(rx:pairing_status().candidates, {
    { id = "a1a2a3a4a5a6", name = "Logitech MX Keys S", kind = "keyboard" },
    { id = "b1b2b3b4b5b6", name = "Logitech M650", kind = "mouse" },
  }, "discovered devices become candidates")
  rx:clear()
  rx:queue_read(report(0x11, 0xff, 0x82, 0xc1, {}))
  rx:pair_candidate("a1a2a3a4a5a6")
  h:assert_eq(data(rx), { long({ 0x11, 0xff, 0x82, 0xc1, 0x01, 0x00 }, KEYS, { 0x01, 20 }) },
    "a keyboard is paired by address with its authentication and 20 bits of entropy")
  h:assert_eq(rx:pairing_status().candidates, nil, "a chosen candidate ends the list")
  h:assert(pump(rx, event_frame(0x4d, 0x00, chars("123456"))), "the passkey refreshes the status")
  local keyboard = rx:pairing_status()
  h:assert_eq({ keyboard.state, keyboard.passkey }, { "passkey", { digits = "123456" } },
    "a keyboard shows the digits to type")
  rx:clear()
  rx:queue_read(report(0x10, 0xff, 0x80, 0x00, {}))
  rx:queue_event(event_frame(0x54, 0x02, { 0x00, 0, 0, 0, 0, 0, 0, 0x03 }))
  local done = rx:pump_events()[1]
  h:assert(done.state_changed and done.children_changed, "a completed pairing registers the new child")
  h:assert_eq(data(rx), { RESTORE, { 0x10, 0xff, 0x80, 0x02, 0x02, 0, 0 } },
    "a completed pairing restores the flags and asks for announcements")
  local paired = rx:pairing_status()
  h:assert_eq({ paired.state, paired.passkey }, { "paired", nil }, "the session ends paired")

  local mouse = receiver()
  start(mouse)
  pump(mouse, details(0x0001, 0x02, 0x00, MOUSE), name(0x0001, "M650"))
  mouse:clear()
  mouse:queue_read(report(0x11, 0xff, 0x82, 0xc1, {}))
  mouse:pair_candidate("b1b2b3b4b5b6")
  h:assert_eq(data(mouse), { long({ 0x11, 0xff, 0x82, 0xc1, 0x01, 0x00 }, MOUSE, { 0x00, 10 }) },
    "a mouse is paired with 10 bits of entropy")
  pump(mouse, event_frame(0x4d, 0x00, joined(chars("613"), { 0, 0, 0 })))
  h:assert_eq(mouse:pairing_status().passkey, { clicks = { "right", "left", "left", "right", "right",
    "left", "left", "right", "left", "right" } }, "a mouse shows the passkey as ten clicks, most significant first")
  mouse:clear()
  mouse:queue_read(report(0x11, 0xff, 0x82, 0xc1, {}))
  mouse:queue_read(report(0x10, 0xff, 0x80, 0x00, {}))
  mouse:stop_pairing()
  h:assert_eq(data(mouse), { long({ 0x11, 0xff, 0x82, 0xc1, 0x02 }), RESTORE },
    "cancelling a pairing cancels it on the receiver and restores the flags")
  h:assert_eq(mouse:pairing_status().state, "idle", "a cancelled pairing is idle")

  local cancelled = receiver()
  start(cancelled)
  cancelled:clear()
  cancelled:queue_read(report(0x10, 0xff, 0x80, 0xc0, {}))
  cancelled:queue_read(report(0x10, 0xff, 0x80, 0x00, {}))
  cancelled:stop_pairing()
  h:assert_eq(data(cancelled), { { 0x10, 0xff, 0x80, 0xc0, 30, 0x02, 0x00 }, RESTORE },
    "cancelling discovery stops it and restores the original flags")

  local full = receiver()
  start(full)
  pump(full, details(0x0001, 0x02, 0x00, MOUSE), name(0x0001, "M650"))
  full:clear()
  full:queue_read(report(0x10, 0xff, 0x8f, 0x82, { 0xc1, 0x05 }))
  full:queue_read(report(0x11, 0xff, 0x82, 0xc1, {}))
  full:queue_read(report(0x10, 0xff, 0x80, 0x00, {}))
  h:assert(not pcall(full.pair_candidate, full, "b1b2b3b4b5b6"), "a full receiver refuses the pairing")
  local refused = full:pairing_status()
  h:assert_eq({ refused.state, refused.error }, { "error", "no free pairing slot on the receiver" },
    "a full receiver is reported")
  local writes = data(full)
  h:assert_eq({ writes[2], writes[3] }, { long({ 0x11, 0xff, 0x82, 0xc1, 0x02 }), RESTORE },
    "a refused pairing is cancelled and the flags restored")
end

local function keyboard_binding_tests(h)
  do
  local profiles = halod.require("lib.hidpp2.profiles")()
  local function tkl_keyboard()
    local ids = {}
    for id = 1, 111 do if id < 80 or id > 96 then ids[#ids + 1] = id end end
    return (profiles.discovered_keyboard(ids))
  end
  local function gkeys(count)
    local out = {}
    for n = 1, count do out[n] = { cid = n } end
    return out
  end
  local gpro = profiles.keyboard_with_remap(tkl_keyboard(), "gkey", gkeys(12))
  for _, variant in ipairs({ gpro.ansi, gpro.iso }) do
    local bound = {}
    for _, mapping in ipairs(variant.keys) do
      if mapping.remap_cid then bound[mapping.key] = mapping.remap_cid end
    end
    for n = 1, 12 do
      h:assert_eq(bound["f" .. n], n, "F" .. n .. " selects G-key " .. n)
    end
    h:assert_eq(bound.escape, nil, "keys outside the function row stay unbound")
  end
  local partial = profiles.keyboard_with_remap(tkl_keyboard(), "gkey", gkeys(3))
  for _, mapping in ipairs(partial.ansi.keys) do
    if mapping.key == "f4" then h:assert_eq(mapping.remap_cid, nil, "F4 is unbound past the G-key count") end
  end
  local function bound_f1(keyboard)
    for _, mapping in ipairs(keyboard.ansi.keys) do
      if mapping.key == "f1" then return mapping.remap_cid end
    end
  end
  local two_buttons = { { cid = 1 }, { cid = 2 } }
  h:assert_eq(bound_f1(profiles.keyboard_with_remap(tkl_keyboard(), "gkey", two_buttons)), 1,
    "a gkey backend binds the function row")
  h:assert_eq(bound_f1(profiles.keyboard_with_remap(tkl_keyboard(), "spy", two_buttons)), nil,
    "a backend without control ids leaves the keyboard alone")
  h:assert_eq(profiles.keyboard_with_remap(nil, "gkey", two_buttons), nil, "a mouse has no keyboard to bind")
  local function bound_key(keyboard, key)
    for _, mapping in ipairs(keyboard.ansi.keys) do
      if mapping.key == key then return mapping.remap_cid end
    end
  end
  local fkc_bound = profiles.keyboard_with_remap(tkl_keyboard(), "fkc", { { cid = 0x0122 }, { cid = 0x014c } })
  h:assert_eq(bound_key(fkc_bound, "a"), 0x0122, "a full-key-customization keyboard binds keys by control id")
  h:assert_eq(bound_key(fkc_bound, "escape"), 0x014c, "every documented standard key binds")
  h:assert_eq(bound_key(fkc_bound, "b"), nil, "keys without a listed control stay unbound")
  local full_ids = {}
  for id = 1, 111 do full_ids[#full_ids + 1] = id end
  for _, id in ipairs({ 153, 155, 156, 157, 158, 180, 181, 182, 183, 184, 185, 186, 187, 188, 210 }) do
    full_ids[#full_ids + 1] = id
  end
  local g915 = profiles.discovered_keyboard(full_ids)
  local g915_keys = {}
  for _, mapping in ipairs(g915.ansi.keys) do g915_keys[mapping.led_id] = mapping end
  h:assert_eq({ g915_keys[153].cell, g915_keys[180].cell }, { { col = 0, row = -1.5 }, { col = 5, row = -1.5 } },
    "vendor keys fill a row above the keys in LED order")
  profiles.keyboard_with_remap(g915, "fkc", { { cid = 0x018f }, { cid = 0x00e5 }, { cid = 0x0122 } })
  h:assert_eq(g915_keys[180].remap_cid, 0x018f, "G1 binds to its G-key control")
  h:assert_eq(g915_keys[155].remap_cid, 0x00e5, "play binds to its media control")
  h:assert_eq(g915_keys[153].remap_cid, nil, "a vendor key without a listed control stays unbound")
  h:assert_eq(g915_keys[1].remap_cid, 0x0122, "standard keys still bind by control id")
  local layouts = profiles.discovered_keyboard(full_ids)
  profiles.keyboard_with_remap(layouts, "fkc",
    { { cid = 0x010b }, { cid = 0x0153 }, { cid = 0x011e }, { cid = 0x0169 }, { cid = 0x016a } })
  local function bound(variant, key)
    for _, mapping in ipairs(variant.keys) do if mapping.key == key then return mapping.remap_cid end end
  end
  h:assert_eq(bound(layouts.ansi, "equals"), 0x0153, "the equals key binds to its control id")
  h:assert_eq(bound(layouts.ansi, "backtick"), 0x010b, "the grave key binds to its control id")
  h:assert_eq(bound(layouts.ansi, "backslash"), 0x011e, "the ANSI backslash key binds to the ANSI id")
  h:assert_eq(bound(layouts.iso, "backslash"), 0x0169, "the ISO hash key binds to the ISO id")
  h:assert_eq(bound(layouts.iso, "iso_extra"), 0x016a, "the ISO key next to left shift binds")
  h:assert_eq(bound(layouts.ansi, "iso_extra"), nil, "the ANSI variant has no ISO key")
  do
  local lit = profiles.keyboard_with_remap(profiles.discovered_keyboard(full_ids), "gkey", gkeys(9))
  local lit_keys = {}
  for _, mapping in ipairs(lit.ansi.keys) do lit_keys[mapping.led_id] = mapping end
  h:assert_eq({ lit_keys[180].remap_cid, lit_keys[188].remap_cid, lit_keys[58].remap_cid }, { 1, 9, nil },
    "G-keys with LEDs of their own bind to their G-key number, leaving the F-row alone")
  local reprog = profiles.keyboard_with_remap(profiles.discovered_keyboard(full_ids), "reprog", { { cid = 0x00e5 } })
  for _, mapping in ipairs(reprog.ansi.keys) do
    if mapping.led_id == 155 then h:assert_eq(mapping.remap_cid, 0x00e5, "a REPROG_CONTROLS keyboard binds media keys") end
  end
  end
  end
end

local function new_feature_tests(h, t)
  local frame = direct_frame
  local open, requests, reset, control, keys = t.open, t.requests, t.reset, t.control, t.keys
  local booleans, fails, broadcast, logged = t.booleans, t.fails, t.broadcast, t.logged
  local function cids(result)
    local out = {}
    for _, button in ipairs(result.key_remap and result.key_remap.buttons or {}) do out[#out + 1] = button.cid end
    return out
  end
  local function clicked(outcome) return outcome and outcome.button_events and outcome.button_events.clicked end
  local LEFT, RIGHT, TAP = 0xf001, 0xf002, 0xf003

  local wheel_info = frame(2, 0x0a, { 0x00, 0x0f, 0x00, 0x78, 0x01, 0x08 })
  local wheel, wheel_result, wheel_callbacks = open({ 0x2150 }, { wheel_info, frame(2, 0x1a, { 0, 0 }) })
  h:assert_eq(cids(wheel_result), { LEFT, RIGHT, TAP }, "a thumb wheel offers left, right and, with the tap capability, tap")
  reset(wheel)
  h:assert_eq(broadcast(wheel_callbacks, wheel, 2, 0, { 0x00, 0x10, 0, 0, 2, 0 }), nil,
    "a thumb wheel that is not diverted reports no rotation")
  reset(wheel, { frame(2, 0x2a, {}), frame(2, 0x1a, { 1, 0 }) })
  wheel_callbacks.set_boolean(wheel, "thumbwheel_diversion", true)
  reset(wheel)
  h:assert_eq(clicked(broadcast(wheel_callbacks, wheel, 2, 0, { 0x00, 0x10, 0, 0, 1, 0 })), { RIGHT, RIGHT },
    "diverted rotation is scaled by native / diverted resolution: 16 x 15 / 120 is two notches")
  h:assert_eq(broadcast(wheel_callbacks, wheel, 2, 0, { 0xff, 0xfc, 0, 0, 2, 0 }), nil,
    "a rotation short of a notch is carried")
  h:assert_eq(clicked(broadcast(wheel_callbacks, wheel, 2, 0, { 0xff, 0xfc, 0, 0, 2, 0 })), { LEFT },
    "the carried rotation completes a notch the other way")
  h:assert_eq(clicked(broadcast(wheel_callbacks, wheel, 2, 0, { 0, 0, 0, 0, 0, 0x08 })), { TAP },
    "a single tap on a wheel at rest is a tap")
  h:assert_eq(broadcast(wheel_callbacks, wheel, 2, 0, { 0, 0, 0, 0, 3, 0x08 }), nil,
    "a tap bit during a roll is the rolling finger, not a tap")
  h:assert_eq(#wheel.transport.written, 0, "thumb wheel events write nothing")
  wheel_callbacks.set_button_mapping(wheel, { cid = LEFT, base = { type = "scroll", axis = "horizontal", clicks = -1 },
    shifted = { type = "native" } })
  h:assert_eq(#wheel.transport.written, 0, "binding a thumb wheel direction writes nothing to the device")
  wheel_callbacks.close(wheel)
  h:assert_eq(requests(wheel, 2), { { 0x2a, 0, 0, 0 } }, "closing hands a diverted thumb wheel back to native reporting")
  local left_wheel, _, left_callbacks = open({ 0x2150 }, { frame(2, 0x0a, { 0x00, 0x0f, 0x00, 0x0f, 0x00, 0x00 }),
    frame(2, 0x1a, { 1, 0 }) })
  h:assert_eq(clicked(broadcast(left_callbacks, left_wheel, 2, 0, { 0x00, 0x01, 0, 0, 1, 0x08 })), { LEFT },
    "a wheel whose positive direction is left reports left; without the tap capability a tap is ignored")

  local page1 = frame(2, 0x0a, { 0x82, 40, 0x80, 41, 0x82, 42, 0x80, 43, 0x80, 44, 0x80, 45, 0x80, 47, 0x80, 48 })
  local gw, gw_result, gw_callbacks = open({ 0x6501 }, { page1, frame(2, 0x0a, { 0x83, 46 }), frame(2, 0x3a, { 0 }) })
  h:assert_eq(requests(gw, 2), { { 0x0a, 0, 0, 0 }, { 0x0a, 0, 8, 0 }, { 0x3a, 0, 1, 0x04 } },
    "the gesture table is read eight fields a page; gesture 46 is the third divertable gesture")
  h:assert_eq({ keys(gw_result, "booleans"), cids(gw_result) }, { { "thumbwheel_diversion" }, { LEFT, RIGHT } },
    "a gesture thumb wheel offers diversion and left/right")
  reset(gw, { frame(2, 0x4a, {}), frame(2, 0x3a, { 0x04 }) })
  gw_callbacks.set_boolean(gw, "thumbwheel_diversion", true)
  h:assert_eq(requests(gw, 2, 4), { { 0x4a, 0, 1, 0x04, 0x04 }, { 0x3a, 0, 1, 0x04, 0 } },
    "diversion writes the gesture's bit at its byte offset and is read back")
  reset(gw, { frame(2, 0x4a, {}), frame(2, 0x3a, { 0x04 }) })
  h:assert(fails(gw_callbacks.set_boolean, gw, "thumbwheel_diversion", false), "a kept diversion fails the write")
  reset(gw)
  h:assert_eq(clicked(broadcast(gw_callbacks, gw, 2, 0, { 0x23, 0x00, 0x03, 0xfe })), { LEFT, LEFT },
    "a step report carries a signed step; negative is left")
  h:assert_eq(clicked(broadcast(gw_callbacks, gw, 2, 0, { 0x23, 0x00, 0x03, 0x01 })), { RIGHT }, "positive is right")
  h:assert_eq(broadcast(gw_callbacks, gw, 2, 0, { 0x11, 0x00, 0x03, 0x01 }), nil, "start and end reports carry no step")
  h:assert_eq(#gw.transport.written, 0, "gesture events write nothing")
  gw_callbacks.close(gw)
  h:assert_eq(requests(gw, 2, 4), { { 0x4a, 0, 1, 0x04, 0 } }, "closing releases the gesture diversion")
  local _, plain_gestures = open({ 0x6501 }, { frame(2, 0x0a, { 0x83, 45, 0x01, 0 }) })
  h:assert_eq(keys(plain_gestures, "booleans"), {}, "a gesture table without gesture 46 offers nothing")
  local both = open({ 0x2150, 0x6501 }, { wheel_info, frame(2, 0x1a, { 0, 0 }) })
  h:assert_eq(#requests(both, 3), 0, "a device with the thumb wheel feature never uses the gesture table for it")

  local cid_info = frame(2, 0x1a, { 0x00, 0xc3, 0x00, 0xc4, 0x30, 0, 0, 0, 0x01 })
  local swipe, swipe_result, swipe_callbacks = open({ 0x1b04 }, { frame(2, 0x0a, { 1 }), cid_info,
    frame(2, 0x2a, { 0x00, 0xc3, 0x00 }) })
  h:assert_eq(requests(swipe, 2)[3], { 0x2a, 0x00, 0xc3, 0 }, "the raw-XY control's reporting is read")
  h:assert_eq(cids(swipe_result), { 0x00c3, 0xf011, 0xf012, 0xf013, 0xf014, 0xf015 },
    "a raw-XY control adds gesture up, down, left, right and tap")
  h:assert_eq(booleans(swipe_callbacks, swipe).gestures, false, "gestures start off")
  reset(swipe, { frame(2, 0x3a, {}), frame(2, 0x2a, { 0x00, 0xc3, 0x11 }) })
  swipe_callbacks.set_boolean(swipe, "gestures", true)
  h:assert_eq(requests(swipe, 2), { { 0x3a, 0x00, 0xc3, 0x33 }, { 0x2a, 0x00, 0xc3, 0 } },
    "gestures divert the control with raw XY and are read back")
  reset(swipe)
  local press = broadcast(swipe_callbacks, swipe, 2, 0, { 0x00, 0xc3 })
  h:assert_eq({ press.button_events.pressed, clicked(press) }, { {}, nil }, "the gesture control itself is not a button press")
  h:assert_eq(clicked(broadcast(swipe_callbacks, swipe, 2, 1, { 0x00, 0x0a, 0xff, 0xc4 })), { 0xf011 },
    "upward travel past the threshold is a swipe up")
  h:assert_eq(broadcast(swipe_callbacks, swipe, 2, 1, { 0x00, 0x00, 0xff, 0x00 }), nil, "one swipe per hold")
  h:assert_eq(clicked(broadcast(swipe_callbacks, swipe, 2, 0, {})), nil, "releasing after a swipe is no tap")
  broadcast(swipe_callbacks, swipe, 2, 0, { 0x00, 0xc3 })
  h:assert_eq(clicked(broadcast(swipe_callbacks, swipe, 2, 1, { 0x00, 0x46, 0x00, 0x10 })), { 0xf014 },
    "rightward travel is a swipe right")
  broadcast(swipe_callbacks, swipe, 2, 0, {})
  broadcast(swipe_callbacks, swipe, 2, 0, { 0x00, 0xc3 })
  h:assert_eq(broadcast(swipe_callbacks, swipe, 2, 1, { 0x00, 0x3c, 0x00, 0x3c }), nil, "a diagonal is no swipe")
  h:assert_eq(clicked(broadcast(swipe_callbacks, swipe, 2, 0, {})), { 0xf015 }, "a hold without a swipe is a tap")
  h:assert_eq(#swipe.transport.written, 0, "gesture events write nothing")
  swipe_callbacks.set_button_mapping(swipe, { cid = 0xf011, base = { type = "media_key", key = "next" },
    shifted = { type = "native" } })
  h:assert_eq(#swipe.transport.written, 0, "binding a gesture direction diverts nothing on the device")
  reset(swipe, { frame(2, 0x3a, {}) })
  swipe_callbacks.set_button_mapping(swipe, { cid = 0x00c3, base = { type = "disable" }, shifted = { type = "native" } })
  h:assert_eq(requests(swipe, 2), { { 0x3a, 0x00, 0xc3, 0x33 } }, "remapping the gesture control keeps raw XY on")
  reset(swipe, { frame(2, 0x3a, {}), frame(2, 0x2a, { 0x00, 0xc3, 0x01 }) })
  swipe_callbacks.set_boolean(swipe, "gestures", false)
  h:assert_eq(requests(swipe, 2)[1], { 0x3a, 0x00, 0xc3, 0x23 }, "turning gestures off keeps a remapped control diverted")
  reset(swipe, { frame(2, 0x3a, {}), frame(2, 0x2a, { 0x00, 0xc3, 0x11 }) })
  swipe_callbacks.set_boolean(swipe, "gestures", true)
  reset(swipe, { frame(2, 0x3a, {}) })
  swipe_callbacks.close(swipe)
  h:assert_eq(requests(swipe, 2), { { 0x3a, 0x00, 0xc3, 0x23 } }, "closing turns raw XY off")

  local before = #logged
  local leds, leds_result, leds_callbacks = open({ 0x1300 }, { frame(2, 0x0a, { 2 }),
    frame(2, 0x1a, { 0, 2, 1, 0x00, 0x03, 1 }), frame(2, 0x1a, { 1, 9, 1, 0x00, 0x02, 0 }), frame(2, 0x2a, { 0 }) })
  h:assert_eq(requests(leds, 2), { { 0x0a, 0, 0, 0 }, { 0x1a, 0, 0, 0 }, { 0x1a, 1, 0, 0 }, { 0x2a, 0, 0, 0 } },
    "LED control reads the count, each LED's info and the software-control state")
  h:assert_eq(#logged, before + 1, "an unknown LED kind is logged")
  local dpi_led, other_led = control(leds_result, "choices", "led_0"), control(leds_result, "choices", "led_1")
  h:assert_eq({ dpi_led.label, #dpi_led.options, other_led.label, other_led.options[1].id },
    { "DPI LED", 2, "LED 2", "on" }, "each LED offers the states its capabilities name")
  h:assert_eq(booleans(leds_callbacks, leds).led_software_control, false, "software control starts as read")
  reset(leds)
  h:assert(fails(leds_callbacks.set_choice, leds, "led_0", 1) and #leds.transport.written == 0,
    "an LED is not written while the firmware controls it")
  reset(leds, { frame(2, 0x3a, {}), frame(2, 0x2a, { 1 }) })
  leds_callbacks.set_boolean(leds, "led_software_control", true)
  h:assert_eq(requests(leds, 2), { { 0x3a, 1, 0, 0 }, { 0x2a, 0, 0, 0 } }, "software control is written and read back")
  reset(leds, { frame(2, 0x5a, {}) })
  leds_callbacks.set_choice(leds, "led_0", 1)
  h:assert_eq(requests(leds, 2), { { 0x5a, 0, 0x00, 0x02 } }, "an LED state is its index and a big-endian state")
  h:assert_eq(leds_callbacks.read_status(leds).choices.led_0, 1, "the acknowledged state is kept")
  reset(leds, { frame(2, 0x3a, {}), frame(2, 0x2a, { 1 }) })
  h:assert(fails(leds_callbacks.set_boolean, leds, "led_software_control", false),
    "a device that keeps software control fails the write")
  reset(leds)
  leds_callbacks.close(leds)
  h:assert_eq(requests(leds, 2), { { 0x3a, 0, 0, 0 } }, "closing hands the LEDs back to the firmware")
  reset(leds, { frame(2, 0x3a, {}), frame(2, 0x2a, { 0 }) })
  leds_callbacks.set_boolean(leds, "led_software_control", false)
  h:assert_eq(leds_callbacks.read_status(leds).choices, nil, "handing the LEDs back forgets their states")
  reset(leds)
  leds_callbacks.close(leds)
  h:assert_eq(#leds.transport.written, 0, "LEDs the plugin never took are left alone on close")

  local function light_reads(on, brightness, kelvin)
    return { frame(2, 0x0a, { on }), frame(2, 0x3a, { 0, brightness }), frame(2, 0x8a, { kelvin >> 8, kelvin & 0xff }) }
  end
  local light, light_result, light_callbacks = open({ 0x1990 }, joined({
    frame(2, 0x2a, { 0x01, 0x00, 20, 0x00, 250, 0x00, 1, 0 }),
    frame(2, 0x7a, { 0x01, 0x0a, 0x8c, 0x19, 0x64, 0x00, 100, 0 }) }, light_reads(1, 100, 4500)))
  h:assert_eq(requests(light, 2), { { 0x2a, 0, 0, 0 }, { 0x7a, 0, 0, 0 }, { 0x0a, 0, 0, 0 }, { 0x3a, 0, 0, 0 },
    { 0x8a, 0, 0, 0 } }, "illumination reads both ranges, then the state, brightness and colour temperature")
  local temperature = control(light_result, "ranges", "light_temperature")
  h:assert_eq({ temperature.min, temperature.max, temperature.step, light_result.ranges.light_temperature },
    { 2700, 6500, 100, 4500 }, "the colour temperature range comes from its info")
  h:assert_eq({ control(light_result, "ranges", "light_brightness").max, light_result.ranges.light_brightness },
    { 250, 100 }, "the brightness range comes from its info")
  h:assert_eq(booleans(light_callbacks, light).light, true, "the light state is bit 0")
  reset(light, joined({ frame(2, 0x9a, {}) }, light_reads(1, 100, 4600)))
  light_callbacks.set_range(light, "light_temperature", 4620)
  h:assert_eq(requests(light, 2)[1], { 0x9a, 0x11, 0xf8, 0 }, "a colour temperature snaps to the step and is big-endian")
  h:assert_eq(#requests(light, 2), 4, "the write is read back")
  reset(light, joined({ frame(2, 0x4a, {}) }, light_reads(1, 100, 4600)))
  h:assert(fails(light_callbacks.set_range, light, "light_brightness", 200), "a kept brightness fails the write")
  reset(light, joined({ frame(2, 0x1a, {}) }, light_reads(0, 100, 4600)))
  light_callbacks.set_boolean(light, "light", false)
  h:assert_eq(requests(light, 2)[1], { 0x1a, 0, 0, 0 }, "the light is switched with fn 1")
  reset(light, light_reads(1, 180, 3000))
  h:assert(broadcast(light_callbacks, light, 2, 1, { 0, 180 }).state_changed, "a brightness event reports a change")
  h:assert_eq({ #requests(light, 2), light_callbacks.read_status(light).ranges.light_brightness,
    booleans(light_callbacks, light).light }, { 3, 180, true }, "an event re-reads the light and writes nothing")
  reset(light)
  h:assert_eq({ broadcast(light_callbacks, light, 2, 3, { 0, 200 }), #light.transport.written }, { nil, 0 },
    "an effective-maximum event is not a light change")
  local _, dim = open({ 0x1990 }, joined({ frame(2, 0x2a, { 0x01, 0x00, 1, 0x00, 100, 0x00, 1, 0 }),
    frame(2, 0x7a, {}) }, { frame(2, 0x0a, { 0 }), frame(2, 0x3a, { 0, 50 }), frame(2, 0x8a, {}) }))
  h:assert_eq(keys(dim, "ranges"), { "light_brightness" }, "a light without colour temperature offers only brightness")
  local litra = { match = { vid = 0x046d, pid = 0xc900, usage_page = 0xff43, usage = 0x0202, vendor_wide = true },
    transport = fake_transport(joined({ wire_frame(0x11, 0xff, 0x00, 0x0a, { 1 }) }, feature_table(0xff, 1, { 0x0001, 0x1990 }),
      { frame(2, 0x2a, { 0x01, 0x00, 20, 0x00, 250, 0x00, 1, 0 }), frame(2, 0x7a, { 0x01, 0x0a, 0x8c, 0x19, 0x64, 0x00, 100, 0 }) },
      light_reads(0, 20, 2700))) }
  local litra_result = plugin().initialize(litra)
  h:assert_eq({ litra_result.ok, litra_result.capabilities }, { true, { "controls" } },
    "a Litra light is driven through its illumination feature")

  local sun, sun_result, sun_callbacks = open({ 0x4301 }, { frame(2, 0x0a, {}) })
  h:assert_eq(requests(sun, 2), { { 0x0a, 1, 1, 0 } }, "the solar dashboard asks for one light report at start")
  h:assert_eq({ sun_result.capabilities, control(sun_result, "ranges", "solar_light_level").read_only,
    keys(sun_result, "actions") }, { { "battery", "controls" }, true, { "solar_measure" } },
    "solar exposes a battery, a read-only light level and a measure action")
  h:assert_eq(sun_callbacks.get_batteries(sun), {}, "no battery is known before the first report")
  reset(sun)
  h:assert(broadcast(sun_callbacks, sun, 2, 1, { 80, 0x01, 0x2c }).state_changed, "a light report is a change")
  h:assert_eq(#sun.transport.written, 0, "a solar report writes nothing")
  local cell = sun_callbacks.get_batteries(sun)[1]
  h:assert_eq({ cell.level, cell.status, sun_callbacks.read_status(sun).ranges.solar_light_level },
    { 80, "charging", 300 }, "the report carries the battery level and the lux; over 200 lux charges")
  broadcast(sun_callbacks, sun, 2, 0, { 60, 0x00, 0x32 })
  h:assert_eq(sun_callbacks.get_batteries(sun)[1].status, "discharging", "a battery report in dim light discharges")
  before = #logged
  broadcast(sun_callbacks, sun, 2, 2, { 150, 0x00, 0x32 })
  h:assert_eq({ #logged, sun_callbacks.get_batteries(sun)[1].level }, { before + 1, 60 },
    "a level above 100 is logged and ignored")
  reset(sun, { frame(2, 0x1a, {}) })
  sun_callbacks.set_choice(sun, "solar_led", 3)
  h:assert_eq({ requests(sun, 2), sun_callbacks.read_status(sun).choices.solar_led }, { { { 0x1a, 3, 0, 0 } }, 3 },
    "the status LED is written and the acknowledged colour kept")
  reset(sun, { frame(2, 0x0a, {}) })
  sun_callbacks.trigger_action(sun, "solar_measure")
  h:assert_eq(requests(sun, 2), { { 0x0a, 1, 1, 0 } }, "measuring asks for a light report")

  local function persisted(cid, action, value, status)
    return frame(2, 0x3a, { cid >> 8, cid & 0xff, 0xff, action, value >> 8, value & 0xff, 0, status })
  end
  local keep, keep_result, keep_callbacks = open({ 0x1c00 }, { frame(2, 0x1a, { 2, 3 }),
    frame(2, 0x2a, { 0x00, 0x52 }), frame(2, 0x2a, { 0x00, 0x53 }) })
  h:assert_eq(requests(keep, 2), { { 0x1a, 0, 0, 0 }, { 0x2a, 0, 0xff, 0 }, { 0x2a, 1, 0xff, 0 } },
    "persistent remap reads the count and each control id for the current host")
  h:assert_eq(cids(keep_result), { 0x52, 0x53 }, "its controls are remappable buttons")
  reset(keep, { frame(2, 0x4a, {}), persisted(0x52, 0x07, 0xcd, 1) })
  keep_callbacks.set_button_mapping(keep, { cid = 0x52, base = { type = "media_key", key = "play" },
    shifted = { type = "native" } })
  h:assert_eq(requests(keep, 2, 7), { { 0x4a, 0x00, 0x52, 0xff, 0x07, 0x00, 0xcd, 0 },
    { 0x3a, 0x00, 0x52, 0xff, 0, 0, 0, 0 } }, "a media key is a consumer-control action, read back")
  reset(keep, { frame(2, 0x4a, {}), persisted(0x53, 0x02, 0x08, 1) })
  keep_callbacks.set_button_mapping(keep, { cid = 0x53, base = { type = "mouse_button", btn = "back" },
    shifted = { type = "native" } })
  h:assert_eq(requests(keep, 2, 6)[1], { 0x4a, 0x00, 0x53, 0xff, 0x02, 0x00, 0x08 }, "a mouse button is its mask")
  reset(keep, { frame(2, 0x4a, {}), persisted(0x53, 0x06, 0xffff, 1) })
  keep_callbacks.set_button_mapping(keep, { cid = 0x53, base = { type = "scroll", axis = "horizontal", clicks = -1 },
    shifted = { type = "native" } })
  h:assert_eq(requests(keep, 2, 6)[1], { 0x4a, 0x00, 0x53, 0xff, 0x06, 0xff, 0xff }, "a horizontal scroll is a pan step")
  reset(keep, { frame(2, 0x4a, {}), persisted(0x53, 0x00, 0, 1) })
  keep_callbacks.set_button_mapping(keep, { cid = 0x53, base = { type = "disable" }, shifted = { type = "native" } })
  h:assert_eq(requests(keep, 2, 6)[1], { 0x4a, 0x00, 0x53, 0xff, 0x00, 0x00, 0x00 }, "disabling stores the empty action")
  reset(keep, { frame(2, 0x4a, {}), persisted(0x53, 0x07, 0xcd, 1) })
  h:assert(fails(keep_callbacks.set_button_mapping, keep, { cid = 0x53, base = { type = "mouse_button", btn = "left" },
    shifted = { type = "native" } }), "a control that keeps another action fails the write")
  reset(keep)
  h:assert(fails(keep_callbacks.set_button_mapping, keep, { cid = 0x53, base = { type = "command", cmd = "x", args = {} },
    shifted = { type = "native" } }) and #keep.transport.written == 0, "an action the device cannot store is refused")
  h:assert(fails(keep_callbacks.set_button_mapping, keep, { cid = 0x53, base = { type = "native" },
    shifted = { type = "disable" } }) and #keep.transport.written == 0, "a shifted action is refused")
  reset(keep, { frame(2, 0x5a, {}), persisted(0x52, 0x00, 0, 0) })
  keep_callbacks.reset_button_mapping(keep, 0x52)
  h:assert_eq(requests(keep, 2), { { 0x5a, 0x00, 0x52, 0xff }, { 0x3a, 0x00, 0x52, 0xff } },
    "resetting restores the default action and reads it back")
  reset(keep, { frame(2, 0x5a, {}), persisted(0x53, 0x00, 0, 1) })
  h:assert(fails(keep_callbacks.reset_button_mapping, keep, 0x53), "a control still remapped after a reset fails")
  local preferred = open({ 0x1b04, 0x1c00 }, { frame(2, 0x0a, { 0 }) })
  h:assert_eq(#requests(preferred, 3), 0, "REPROG_CONTROLS_V4 is preferred over persistent remap")
end

local function mx_settings_tests(h)
  local frame = direct_frame
  local function open(codes, replies, options)
    options = options or {}
    local walk = joined({ wire_frame(0x10, 0xff, 0x00, 0x0a, { 1 }) },
      feature_table(0xff, 1, joined({ 0x0001 }, codes), options.versions))
    local callbacks = options.callbacks or plugin()
    local dev = { match = { vid = 0x046d, pid = 0xc0de, usage_page = 0xff00, usage = 1 },
      transport = fake_transport(joined(walk, replies)) }
    local result = callbacks.initialize(dev)
    return dev, result, callbacks
  end
  local function requests(dev, index, width)
    local out = {}
    for _, w in ipairs(dev.transport.written) do
      if w[3] == index then out[#out + 1] = { table.unpack(w, 4, 4 + (width or 3)) } end
    end
    return out
  end
  local function reset(dev, replies)
    dev.transport.written, dev.transport.replies = {}, replies or {}
  end
  local function control(result, kind, key)
    for _, entry in ipairs(result.controls and result.controls[kind] or {}) do
      if entry.key == key then return entry end
    end
  end
  local function keys(result, kind)
    local out = {}
    for _, entry in ipairs(result.controls and result.controls[kind] or {}) do out[#out + 1] = entry.key end
    return out
  end
  local function booleans(callbacks, dev)
    local out = {}
    for _, entry in ipairs(callbacks.get_booleans(dev)) do out[entry.key] = entry.value end
    return out
  end
  local function fails(fn, ...)
    local ok, err = pcall(fn, ...)
    return not ok and tostring(err) or nil
  end
  local function broadcast(callbacks, dev, index, func, data)
    return callbacks.event(dev, { transport = "hid", report = frame(index, func << 4, data) })
  end
  local original_log, logged = log, {}
  log = function(message, level) if level ~= "debug" and level ~= "trace" then logged[#logged + 1] = message end end

  local shift, shift_result, shift_callbacks = open({ 0x2111 }, {
    frame(2, 0x0a, { 0x01, 10, 50, 40 }), frame(2, 0x1a, { 2, 30, 50 }) })
  h:assert(shift_result.ok, "a SmartShift wheel initializes")
  h:assert_eq(requests(shift, 2), { { 0x0a, 0, 0, 0 }, { 0x1a, 0, 0, 0 } },
    "SmartShift reads its capabilities (fn 0) then its status (fn 1)")
  h:assert_eq(keys(shift_result, "booleans"), { "smartshift_ratchet" }, "SmartShift exposes the ratchet mode")
  h:assert_eq({ shift_result.ranges.smartshift_threshold, shift_result.ranges.smartshift_torque }, { 30, 50 },
    "the threshold and the torque come from the status reply")
  h:assert_eq(control(shift_result, "ranges", "smartshift_threshold").max, 255,
    "the threshold reaches 0xFF, a permanent ratchet")
  reset(shift, { frame(2, 0x2a, { 2, 20, 50 }) })
  shift_callbacks.set_range(shift, "smartshift_threshold", 20)
  h:assert_eq(requests(shift, 2), { { 0x2a, 0, 20, 0 } }, "a threshold write leaves the mode and torque unchanged")
  reset(shift, { frame(2, 0x2a, { 1, 20, 50 }) })
  shift_callbacks.set_boolean(shift, "smartshift_ratchet", false)
  h:assert_eq(requests(shift, 2), { { 0x2a, 1, 0, 0 } }, "free spin is mode 1")
  reset(shift, { frame(2, 0x2a, { 1, 20, 80 }) })
  shift_callbacks.set_range(shift, "smartshift_torque", 80)
  h:assert_eq(requests(shift, 2), { { 0x2a, 0, 0, 80 } }, "a torque write carries only the torque")
  h:assert_eq(shift_callbacks.read_status(shift).ranges, { smartshift_threshold = 20, smartshift_torque = 80 },
    "the written SmartShift values reach the host")
  reset(shift, { frame(2, 0x2a, { 1, 20, 80 }) })
  h:assert(fails(shift_callbacks.set_range, shift, "smartshift_threshold", 40),
    "a SmartShift reply that keeps the old threshold fails the write")
  reset(shift, { frame(2, 0x1a, { 2, 20, 80 }) })
  h:assert_eq(booleans(shift_callbacks, shift).smartshift_ratchet, true,
    "the ratchet mode is re-read, the wheel button changes it")
  h:assert_eq(requests(shift, 2), { { 0x1a, 0, 0, 0 } }, "the ratchet re-read is one status request")
  local again = open({ 0x2111 }, { frame(2, 0x0a, { 0x01, 10, 50, 40 }), frame(2, 0x1a, { 1, 30, 50 }),
    frame(2, 0x2a, { 2, 20, 80 }) }, { callbacks = shift_callbacks })
  h:assert_eq(requests(again, 2), { { 0x0a, 0, 0, 0 }, { 0x1a, 0, 0, 0 }, { 0x2a, 2, 20, 80 } },
    "a reconnected wheel gets the SmartShift values it lost")
  local fresh = open({ 0x2111 }, { frame(2, 0x0a, { 0x00 }), frame(2, 0x1a, { 2, 30, 0 }) })
  h:assert_eq(#requests(fresh, 2), 2, "a wheel nothing was written to is only read")
  h:assert_eq(keys(select(2, open({ 0x2111 }, { frame(2, 0x0a, { 0x00 }), frame(2, 0x1a, { 2, 30, 0 }) })), "ranges"),
    { "smartshift_threshold" }, "torque is offered only with the tunable-torque capability")

  local before_unknown = #logged
  local legacy, legacy_result, legacy_callbacks = open({ 0x2110 }, { frame(2, 0x0a, { 7, 0xff, 10 }) })
  h:assert_eq(requests(legacy, 2), { { 0x0a, 0, 0, 0 } }, "the older SmartShift reads its status with fn 0")
  h:assert_eq(#logged, before_unknown + 1, "an unknown SmartShift mode is logged")
  h:assert_eq(legacy_result.ranges.smartshift_threshold, 255, "auto-disengage 0xFF is the top of the range")
  reset(legacy, { frame(2, 0x1a, { 2, 0xff, 10 }) })
  legacy_callbacks.set_boolean(legacy, "smartshift_ratchet", true)
  h:assert_eq(requests(legacy, 2), { { 0x1a, 2, 0, 0 } }, "the older SmartShift writes with fn 1")
  local preferred = open({ 0x2111, 0x2110 }, { frame(2, 0x0a, { 0 }), frame(2, 0x1a, { 2, 30, 0 }) })
  h:assert_eq({ #requests(preferred, 2), #requests(preferred, 3) }, { 2, 0 }, "SmartShift Enhanced is preferred over SmartShift")

  local wheel_info = frame(2, 0x0a, { 0x00, 0x0f, 0x00, 0x78, 0x01, 0x08 })
  local wheel, wheel_result, wheel_callbacks = open({ 0x2150 }, { wheel_info, frame(2, 0x1a, { 0, 0 }) })
  h:assert_eq(requests(wheel, 2), { { 0x0a, 0, 0, 0 }, { 0x1a, 0, 0, 0 } },
    "the thumb wheel reads its info with fn 0 and its status with fn 1")
  h:assert_eq(keys(wheel_result, "booleans"), { "thumbwheel_invert", "thumbwheel_diversion" },
    "the thumb wheel exposes direction and diversion")
  reset(wheel, { frame(2, 0x2a, {}), frame(2, 0x1a, { 0, 1 }) })
  wheel_callbacks.set_boolean(wheel, "thumbwheel_invert", true)
  h:assert_eq(requests(wheel, 2), { { 0x2a, 0, 1, 0 }, { 0x1a, 0, 0, 0 } },
    "an inversion write keeps native reporting and reads the status back")
  reset(wheel, { frame(2, 0x2a, {}), frame(2, 0x1a, { 1, 1 }) })
  wheel_callbacks.set_boolean(wheel, "thumbwheel_diversion", true)
  h:assert_eq(requests(wheel, 2), { { 0x2a, 1, 1, 0 }, { 0x1a, 0, 0, 0 } }, "diversion is reporting mode 1")
  reset(wheel, { frame(2, 0x2a, {}), frame(2, 0x1a, { 1, 1 }) })
  h:assert(fails(wheel_callbacks.set_boolean, wheel, "thumbwheel_invert", false),
    "a thumb wheel that keeps its direction fails the write")

  local crown, crown_result, crown_callbacks = open({ 0x4600 }, {
    frame(2, 0x0a, { 0x04, 0, 0, 24, 0, 24 }), frame(2, 0x1a, { 1, 1, 0, 0, 0 }) })
  h:assert_eq(keys(crown_result, "booleans"), { "crown_ratchet" }, "a crown with a mechanised ratchet exposes it")
  reset(crown, { frame(2, 0x2a, {}), frame(2, 0x1a, { 1, 2, 0, 0, 0 }) })
  crown_callbacks.set_boolean(crown, "crown_ratchet", true)
  h:assert_eq(requests(crown, 2, 5), { { 0x2a, 0, 2, 0, 0, 0 }, { 0x1a, 0, 0, 0, 0, 0 } },
    "a crown ratchet write leaves every other mode field unchanged and is read back")
  local plain_crown, plain_result = open({ 0x4600 }, { frame(2, 0x0a, { 0x03 }) })
  h:assert_eq({ #requests(plain_crown, 2), keys(plain_result, "booleans") }, { 1, {} },
    "a crown without a ratchet only answers its info")

  local pages = { frame(2, 0x2a, { 0, 0, 0, 0x00, 0x64, 0xe0, 0x32, 0x01, 0x90, 0x03, 0x20, 0x06, 0x40, 0x0c, 0x80, 0x19 }),
    frame(2, 0x2a, { 0, 0, 1, 0x00 }) }
  local function params(dpi, lod) return frame(2, 0x5a, { 0, dpi >> 8, dpi & 0xff, 0x03, 0x20, dpi >> 8, dpi & 0xff, 0x03, 0x20, lod }) end
  local sensor, sensor_result, sensor_callbacks = open({ 0x2202 }, joined(
    { frame(2, 0x0a, { 1 }), frame(2, 0x1a, { 0, 5, 0x03 }) }, pages, { params(800, 2) }))
  h:assert_eq(requests(sensor, 2), { { 0x0a, 0, 0, 0 }, { 0x1a, 0, 0, 0 }, { 0x2a, 0, 0, 0 }, { 0x2a, 0, 0, 1 },
    { 0x5a, 0, 0, 0 } }, "extended DPI reads the sensors, sensor 0's capabilities, its X ranges page by page and its parameters")
  h:assert_eq(sensor_result.dpi.available_dpis, { 100, 150, 200, 250, 300, 350, 400, 800, 1600, 3200, 6400 },
    "a range marker steps from the previous value; a word split across pages is joined")
  h:assert_eq(sensor_result.dpi.current, 800, "the current DPI is the X parameter")
  h:assert(sensor_result.capabilities[1] == "dpi", "extended DPI publishes the dpi capability")
  reset(sensor, { params(800, 2), frame(2, 0x6a, { 0 }), params(1600, 2) })
  sensor_callbacks.set_dpi(sensor, 1600)
  h:assert_eq(requests(sensor, 2, 6), { { 0x5a, 0, 0, 0, 0, 0, 0 }, { 0x6a, 0, 0x06, 0x40, 0x06, 0x40, 2 },
    { 0x5a, 0, 0, 0, 0, 0, 0 } }, "a DPI write locks Y to X, keeps the lift-off distance and is read back")
  reset(sensor, { params(1600, 2), frame(2, 0x6a, { 0 }), params(1600, 2), frame(2, 0x6a, { 0 }), params(3200, 2) })
  sensor_callbacks.set_dpi(sensor, 3200)
  h:assert_eq(#requests(sensor, 2), 5, "a DPI the sensor did not take is written once more")
  reset(sensor, { params(3200, 2), frame(2, 0x6a, { 0 }), params(3200, 2), frame(2, 0x6a, { 0 }), params(3200, 2) })
  h:assert(fails(sensor_callbacks.set_dpi, sensor, 400), "a DPI the sensor keeps refusing fails the write")
  reset(sensor, { params(400, 2) })
  local dpi_event = broadcast(sensor_callbacks, sensor, 2, 0, { 0, 0x01, 0x90 })
  h:assert(dpi_event and dpi_event.state_changed, "a DPI broadcast reports a state change")
  h:assert_eq({ requests(sensor, 2), sensor.current_dpi }, { { { 0x5a, 0, 0, 0 } }, 400 },
    "a DPI broadcast re-reads the parameters and writes nothing")
  local flat, _, flat_callbacks = open({ 0x2202 }, joined(
    { frame(2, 0x0a, { 1 }), frame(2, 0x1a, { 0, 5, 0x00 }) }, pages, { params(800, 0) }))
  reset(flat, { params(800, 0), frame(2, 0x6a, { 0 }), params(1600, 0) })
  flat_callbacks.set_dpi(flat, 1600)
  h:assert_eq(requests(flat, 2, 6)[2], { 0x6a, 0, 0x06, 0x40, 0, 0, 0 },
    "a sensor without a Y axis or lift-off control gets zero for both")

  local hosts, hosts_result, hosts_callbacks = open({ 0x1814, 0x1815 }, {
    frame(2, 0x0a, { 3, 0, 0 }), frame(3, 0x0a, { 0x03, 0, 3, 0 }),
    frame(3, 0x1a, { 0, 1, 3, 1, 18, 32 }),
    frame(3, 0x3a, joined({ 0, 0 }, chars("Living Room La"))), frame(3, 0x3a, joined({ 0, 14 }, chars("ptop"))),
    frame(3, 0x1a, { 1, 0, 4, 1, 3, 32 }), frame(3, 0x3a, joined({ 1, 0 }, chars("Mac"))),
    frame(3, 0x1a, { 2, 0, 0, 0, 0, 32 }) })
  h:assert_eq(requests(hosts, 3), { { 0x0a, 0, 0, 0 }, { 0x1a, 0, 0, 0 }, { 0x3a, 0, 0, 0 }, { 0x3a, 0, 14, 0 },
    { 0x1a, 1, 0, 0 }, { 0x3a, 1, 0, 0 }, { 0x1a, 2, 0, 0 } }, "host names are read 14 bytes at a time by offset")
  local host_choice = control(hosts_result, "choices", "easy_switch_host")
  h:assert_eq({ host_choice.options[1].label, host_choice.options[2].label, host_choice.options[3].label },
    { "Host 1: Living Room Laptop", "Host 2: Mac", "Host 3 (empty)" },
    "each host is named by its computer; a slot reported empty that holds a name is paired")
  h:assert_eq(hosts_result.choices.easy_switch_host, 0, "the current host is selected")
  reset(hosts)
  h:assert(fails(hosts_callbacks.set_choice, hosts, "easy_switch_host", 2), "an empty host slot is refused")
  h:assert(fails(hosts_callbacks.set_choice, hosts, "easy_switch_host", 3), "a host beyond the count is refused")
  hosts_callbacks.set_choice(hosts, "easy_switch_host", 0)
  h:assert_eq(#hosts.transport.written, 0, "switching to the current host sends nothing")
  hosts_callbacks.set_choice(hosts, "easy_switch_host", 1)
  h:assert_eq(requests(hosts, 2), { { 0x1a, 1, 0, 0 } }, "a host switch is one setCurrentHost request")
  h:assert_eq(#hosts.transport.written, 1, "the switch waits for no reply: the device leaves")
  h:assert_eq(hosts_callbacks.read_status(hosts).choices.easy_switch_host, 1, "the new host is reported")
  local _, bare_result = open({ 0x1814 }, { frame(2, 0x0a, { 2, 0, 0 }) })
  local bare_choice = control(bare_result, "choices", "easy_switch_host")
  h:assert_eq({ bare_choice.options[1].label, bare_choice.options[2].label }, { "Host 1", "Host 2" },
    "without HOSTS_INFO the hosts are numbered")

  local function backlight_config(mode, level, out, enabled)
    return frame(2, 0x0a, { enabled == false and 0 or 1, 0x24 | (mode << 3), 0x2c, 0x07, 0x00, level, out, 0,
      out, 0, 0x3c, 0, 0x78, 0 })
  end
  local function backlight_info(level, status) return frame(2, 0x2a, { 8, level, status or 2, 0 }) end
  local light, light_result, light_callbacks = open({ 0x1982 }, { backlight_config(1, 4, 12), backlight_info(4) },
    { versions = { [0x1982] = 3 } })
  h:assert_eq(requests(light, 2), { { 0x0a, 0, 0, 0 }, { 0x2a, 0, 0, 0 } }, "the backlight reads its config then its info")
  h:assert_eq({ keys(light_result, "booleans"), keys(light_result, "ranges") },
    { { "backlight", "backlight_auto", "backlight_power_save" }, { "backlight_level", "backlight_timeout" } },
    "a version 3 backlight with manual, automatic and power-saving support exposes each")
  h:assert_eq({ light_result.ranges.backlight_level, light_result.ranges.backlight_timeout }, { 4, 60 },
    "the level comes from the info and the timeout is in seconds")
  h:assert_eq(booleans(light_callbacks, light), { backlight = true, backlight_auto = true, backlight_power_save = true },
    "the backlight booleans come from the config")
  reset(light, { backlight_config(1, 4, 12), backlight_info(4), frame(2, 0x1a, {}),
    backlight_config(3, 6, 12), backlight_info(6, 5) })
  light_callbacks.set_range(light, "backlight_level", 6)
  h:assert_eq(requests(light, 2, 12)[3], { 0x1a, 1, 0x3c, 0xff, 6, 12, 0, 12, 0, 0x3c, 0, 0x78, 0 },
    "a level write is a whole config in permanent manual mode with the effect unchanged and the other bits kept")
  h:assert_eq(#requests(light, 2), 5, "a backlight write reads the config first and back afterwards")
  reset(light, { backlight_config(3, 6, 12), backlight_info(6, 5), frame(2, 0x1a, {}),
    backlight_config(3, 6, 6), backlight_info(6, 5) })
  light_callbacks.set_range(light, "backlight_timeout", 30)
  h:assert_eq(requests(light, 2, 12)[3], { 0x1a, 1, 0x3c, 0xff, 6, 6, 0, 6, 0, 0x3c, 0, 0x78, 0 },
    "a timeout sets both inactivity fades in 5-second units")
  reset(light, { backlight_config(3, 6, 6), backlight_info(6, 5), frame(2, 0x1a, {}),
    backlight_config(3, 6, 6), backlight_info(6, 5) })
  h:assert(fails(light_callbacks.set_boolean, light, "backlight", false), "a backlight that stays on fails the write")
  reset(light, { backlight_config(2, 6, 6), backlight_info(6, 4), frame(2, 0x1a, {}),
    backlight_config(1, 6, 6, false), backlight_info(6, 0) })
  light_callbacks.set_boolean(light, "backlight", false)
  h:assert_eq(requests(light, 2, 3)[3], { 0x1a, 0, 0x2c, 0xff }, "temporary manual mode is written as automatic")
  reset(light, { backlight_config(1, 2, 6), backlight_info(2) })
  local light_event = broadcast(light_callbacks, light, 2, 0, { 8, 2, 2, 0 })
  h:assert(light_event and light_event.state_changed, "a backlight broadcast reports a state change")
  h:assert_eq(requests(light, 2), { { 0x0a, 0, 0, 0 }, { 0x2a, 0, 0, 0 } }, "a backlight broadcast only re-reads")
  h:assert_eq(light_callbacks.read_status(light).ranges.backlight_level, 2, "the re-read level reaches the host")
  local _, old_light = open({ 0x1982 }, { backlight_config(1, 4, 12), backlight_info(4) })
  h:assert_eq(keys(old_light, "ranges"), {}, "level and timeout need backlight version 3")

  local fn, fn_result, fn_callbacks = open({ 0x40a2 }, { frame(2, 0x0a, { 1, 0 }) })
  h:assert_eq({ requests(fn, 2), keys(fn_result, "booleans") }, { { { 0x0a, 0, 0, 0 } }, { "fn_inversion" } },
    "Fn inversion with a default state reads fn 0")
  reset(fn, { frame(2, 0x1a, { 0, 0 }) })
  fn_callbacks.set_boolean(fn, "fn_inversion", false)
  h:assert_eq(requests(fn, 2), { { 0x1a, 0, 0, 0 } }, "its write carries only the state")
  reset(fn, { frame(2, 0x1a, { 0, 0 }) })
  h:assert(fails(fn_callbacks.set_boolean, fn, "fn_inversion", true), "a reply with the old state fails the write")
  reset(fn, { frame(2, 0x0a, { 1, 0 }) })
  h:assert(broadcast(fn_callbacks, fn, 2, 1, { 1, 0 }).state_changed, "an unsolicited fn 1 report is a broadcast")
  h:assert_eq(requests(fn, 2), { { 0x0a, 0, 0, 0 } }, "the Fn-inversion broadcast re-reads the state")
  reset(fn, { frame(2, 0x0a, { 1, 0 }) })
  h:assert_eq({ broadcast(fn_callbacks, fn, 2, 0, { 1, 0 }), #fn.transport.written }, { nil, 0 },
    "an unsolicited fn 0 report is not")
  local legacy_fn, _, legacy_fn_callbacks = open({ 0x40a0 }, { frame(2, 0x0a, { 0x11 }) })
  reset(legacy_fn, { frame(2, 0x0a, { 0x31 }) })
  h:assert_eq(booleans(legacy_fn_callbacks, legacy_fn).fn_inversion, true, "the oldest Fn inversion is the low nibble")
  reset(legacy_fn, { frame(2, 0x1a, {}), frame(2, 0x0a, { 0x10 }) })
  legacy_fn_callbacks.set_boolean(legacy_fn, "fn_inversion", false)
  h:assert_eq(requests(legacy_fn, 2), { { 0x1a, 0, 0, 0 }, { 0x0a, 0, 0, 0 } },
    "the oldest Fn inversion answers no state, so the write is read back")
  reset(legacy_fn, { frame(2, 0x1a, {}), frame(2, 0x0a, { 0x10 }) })
  h:assert(fails(legacy_fn_callbacks.set_boolean, legacy_fn, "fn_inversion", true), "and a kept state fails it")
  local both_fn = open({ 0x40a0, 0x40a2 }, { frame(3, 0x0a, { 0, 0 }) })
  h:assert_eq({ #requests(both_fn, 2), #requests(both_fn, 3) }, { 0, 1 }, "0x40a2 is preferred over 0x40a0")

  local keys_dev, keys_result, keys_callbacks = open({ 0x4521 }, { frame(2, 0x0a, { 0x13 }), frame(2, 0x1a, { 0x01 }) })
  h:assert_eq(keys(keys_result, "booleans"), { "disable_caps_lock", "disable_num_lock", "disable_windows_key" },
    "only the keys the capability mask names can be disabled")
  h:assert_eq(booleans(keys_callbacks, keys_dev),
    { disable_caps_lock = true, disable_num_lock = false, disable_windows_key = false }, "the disabled set decodes")
  reset(keys_dev, { frame(2, 0x2a, { 0x03 }), frame(2, 0x1a, { 0x03 }) })
  keys_callbacks.set_boolean(keys_dev, "disable_num_lock", true)
  h:assert_eq(requests(keys_dev, 2), { { 0x2a, 0x03, 0, 0 }, { 0x1a, 0, 0, 0 } },
    "disabling a key writes the whole set and reads it back")
  reset(keys_dev, { frame(2, 0x2a, { 0x03 }), frame(2, 0x1a, { 0x03 }) })
  h:assert(fails(keys_callbacks.set_boolean, keys_dev, "disable_caps_lock", false), "a kept key fails the write")
  reset(keys_dev, { frame(2, 0x1a, { 0x10 }) })
  h:assert(broadcast(keys_callbacks, keys_dev, 2, 2, { 0x10 }).state_changed, "an unsolicited fn 2 report is a broadcast")
  h:assert_eq(booleans(keys_callbacks, keys_dev).disable_windows_key, true, "the broadcast re-reads the disabled set")

  local multi, multi_result, multi_callbacks = open({ 0x4531 }, { frame(2, 0x0a, { 0x02, 0x00, 2, 3, 3, 1, 1 }),
    frame(2, 0x1a, { 0, 0, 0x01, 0x00 }), frame(2, 0x1a, { 0, 1, 0x04, 0x00 }), frame(2, 0x1a, { 1, 2, 0x20, 0x00 }) })
  h:assert_eq(requests(multi, 2), { { 0x0a, 0, 0, 0 }, { 0x1a, 0, 0, 0 }, { 0x1a, 1, 0, 0 }, { 0x1a, 2, 0, 0 } },
    "the platforms are named from every descriptor")
  local layout = control(multi_result, "choices", "platform")
  h:assert_eq({ layout.options[1].label, layout.options[2].label, multi_result.choices.platform },
    { "Windows / Linux", "macOS", 1 }, "each platform lists its operating systems")
  reset(multi, { frame(2, 0x3a, {}), frame(2, 0x2a, { 1, 1, 0, 3 }) })
  multi_callbacks.set_choice(multi, "platform", 0)
  h:assert_eq(requests(multi, 2), { { 0x3a, 1, 0, 0 }, { 0x2a, 1, 0, 0 } },
    "a platform is set for the current host and read back")
  reset(multi, { frame(2, 0x3a, {}), frame(2, 0x2a, { 1, 1, 0, 3 }) })
  h:assert(fails(multi_callbacks.set_choice, multi, "platform", 1), "a host that keeps its platform fails the write")
  reset(multi, { frame(2, 0x0a, { 0x02, 0x00, 2, 3, 3, 1, 1 }) })
  h:assert(broadcast(multi_callbacks, multi, 2, 3, { 1, 1, 2 }).state_changed, "any unsolicited platform report is a broadcast")
  h:assert_eq(multi_callbacks.read_status(multi).choices.platform, 1, "the broadcast re-reads the platform")
  local fixed, _, fixed_callbacks = open({ 0x4531 }, { frame(2, 0x0a, { 0x01, 0x00, 1, 0, 3, 1, 0 }) })
  reset(fixed)
  h:assert(fails(fixed_callbacks.set_choice, fixed, "platform", 0) and #fixed.transport.written == 0,
    "a device without the set capability is not written")
  local dual, dual_result, dual_callbacks = open({ 0x4530 }, { frame(2, 0x0a, { 1 }) })
  h:assert_eq(dual_result.choices.platform, 1, "the two-platform feature reads fn 0")
  reset(dual, { frame(2, 0x2a, { 0 }), frame(2, 0x0a, { 0 }) })
  dual_callbacks.set_choice(dual, "platform", 0)
  h:assert_eq(requests(dual, 2), { { 0x2a, 0, 0, 0 }, { 0x0a, 0, 0, 0 } }, "it is set with fn 2 and read back")

  local locks, locks_result, locks_callbacks = open({ 0x4220 }, { frame(2, 0x0a, { 0x02 }) })
  h:assert(control(locks_result, "booleans", "caps_lock").read_only, "lock key states are read-only")
  h:assert_eq(booleans(locks_callbacks, locks), { num_lock = false, caps_lock = true, scroll_lock = false },
    "bit 0 is Num Lock, bit 1 Caps Lock, bit 2 Scroll Lock")
  reset(locks, { frame(2, 0x0a, { 0x05 }) })
  h:assert(broadcast(locks_callbacks, locks, 2, 0, { 0x05 }).state_changed, "a lock-key report is a broadcast")
  h:assert_eq({ requests(locks, 2), booleans(locks_callbacks, locks) },
    { { { 0x0a, 0, 0, 0 } }, { num_lock = true, caps_lock = false, scroll_lock = true } },
    "the broadcast re-reads the lock keys")

  local cell, cell_result, cell_callbacks = open({ 0x1000 }, {})
  h:assert_eq(cell_result.capabilities, { "battery" }, "BATTERY_STATUS publishes a battery")
  local function battery(level, status)
    reset(cell, { frame(2, 0x0a, { level, 0, status }) })
    return cell_callbacks.get_batteries(cell)[1]
  end
  local discharging = battery(50, 0)
  h:assert_eq({ discharging.level, discharging.status }, { 50, "discharging" }, "status 0 is discharging")
  h:assert_eq(requests(cell, 2), { { 0x0a, 0, 0, 0 } }, "the battery level is fn 0")
  local charging = battery(30, 2)
  h:assert_eq({ charging.level, charging.status }, { 30, "charging" }, "almost full is charging")
  local full = battery(0, 3)
  h:assert_eq({ full.level, full.status }, { 100, "full" }, "a completed charge is a full battery")
  h:assert_eq(battery(0, 1), nil, "charging without a level is no reading")
  before_unknown = #logged
  h:assert_eq(battery(40, 9).status, "unknown", "a status above 7 is unknown")
  h:assert_eq(#logged, before_unknown + 1, "and is logged")
  reset(cell, { frame(2, 0x0a, { 45, 0, 0 }) })
  h:assert(broadcast(cell_callbacks, cell, 2, 0, { 45, 0, 0 }).state_changed, "a battery broadcast reports a change")

  local info_dev, info_result = open({ 0x2100, 0x2200 }, { frame(2, 0x0a, { 0x04, 24, 3 }),
    frame(3, 0x0a, { 0x03, 0xe8, 0x02 }) })
  h:assert_eq({ requests(info_dev, 2), requests(info_dev, 3) }, { { { 0x0a, 0, 0, 0 } }, { { 0x0a, 0, 0, 0 } } },
    "wheel and pointer information are one fn 0 read each")
  h:assert_eq({ info_result.ranges.wheel_ratchets, info_result.ranges.wheel_lines,
    info_result.ranges.sensor_resolution, info_result.ranges.pointer_acceleration }, { 24, 3, 1000, 2 },
    "ratchets, lines, sensor resolution and acceleration decode")
  h:assert(control(info_result, "ranges", "sensor_resolution").read_only, "the information is read-only")

  local speed, speed_result, speed_callbacks = open({ 0x2205 }, { frame(2, 0x0a, { 0x01, 0x00 }) })
  h:assert_eq(speed_result.ranges.pointer_speed, 100, "0x0100 is 1x")
  reset(speed, { frame(2, 0x1a, { 0x02, 0x00 }), frame(2, 0x0a, { 0x02, 0x00 }) })
  speed_callbacks.set_range(speed, "pointer_speed", 200)
  h:assert_eq(requests(speed, 2), { { 0x1a, 0x02, 0x00, 0 }, { 0x0a, 0, 0, 0 } },
    "a speed is written in 8.8 fixed point and read back")
  reset(speed, { frame(2, 0x1a, { 0x03, 0x00 }), frame(2, 0x0a, { 0x03, 0x00 }) })
  speed_callbacks.set_range(speed, "pointer_speed", 900)
  h:assert_eq(requests(speed, 2)[1], { 0x1a, 0x03, 0x00, 0 }, "a speed is clamped to 3x before the write")
  reset(speed, { frame(2, 0x1a, { 0x03, 0x00 }), frame(2, 0x0a, { 0x03, 0x00 }) })
  h:assert(fails(speed_callbacks.set_range, speed, "pointer_speed", 50), "a kept speed fails the write")
  local _, wild = open({ 0x2205 }, { frame(2, 0x0a, { 0xff, 0xff }) })
  h:assert_eq(wild.ranges.pointer_speed, 300, "a stored factor beyond 3x reads as 3x")

  local mode, mode_result, mode_callbacks = open({ 0x8090 }, { frame(2, 0x2a, { 0x00, 0x02 }), frame(2, 0x0a, { 0x01 }) })
  h:assert_eq(requests(mode, 2), { { 0x2a, 0, 0, 0 }, { 0x0a, 0, 0, 0 } }, "mode status reads its config then its state")
  h:assert(not control(mode_result, "booleans", "performance_mode").read_only, "a software switch makes it writable")
  reset(mode, { frame(2, 0x1a, {}), frame(2, 0x0a, { 0x00 }) })
  mode_callbacks.set_boolean(mode, "performance_mode", false)
  h:assert_eq(requests(mode, 2, 4), { { 0x1a, 0, 0, 0x01, 0 }, { 0x0a, 0, 0, 0, 0 } },
    "a mode write masks the performance bit and is read back")
  local _, locked = open({ 0x8090 }, { frame(2, 0x2a, { 0x02, 0x01 }), frame(2, 0x0a, { 0x00 }) })
  h:assert(control(locked, "booleans", "performance_mode").read_only, "a hardware-only switch is read-only")

  local buzz, buzz_result, buzz_callbacks = open({ 0x19b0 }, { frame(2, 0x1a, { 0x03, 60, 0x45 }) })
  h:assert_eq({ requests(buzz, 2), buzz_result.ranges.haptic_intensity }, { { { 0x1a, 0, 0, 0 } }, 60 },
    "haptics read their configuration with fn 1")
  reset(buzz, { frame(2, 0x2a, { 0x03, 80, 0x45 }) })
  buzz_callbacks.set_range(buzz, "haptic_intensity", 80)
  h:assert_eq(requests(buzz, 2), { { 0x2a, 0x03, 80, 0 } }, "an intensity write keeps the flags")
  reset(buzz, { frame(2, 0x2a, { 0x02, 80, 0x45 }) })
  buzz_callbacks.set_boolean(buzz, "haptics", false)
  h:assert_eq(requests(buzz, 2), { { 0x2a, 0x02, 80, 0 } }, "disabling haptics keeps power saving and the intensity")
  reset(buzz, { frame(2, 0x2a, { 0x02, 80, 0x45 }) })
  h:assert(fails(buzz_callbacks.set_range, buzz, "haptic_intensity", 20), "a kept intensity fails the write")

  local force, force_result, force_callbacks = open({ 0x19c0 }, { frame(2, 0x0a, { 1 }),
    frame(2, 0x1a, { 0x00, 0x01, 0x01, 0x00, 0x02, 0x00, 0x00, 0x80 }), frame(2, 0x2a, { 0x01, 0x40 }) })
  h:assert_eq(requests(force, 2), { { 0x0a, 0, 0, 0 }, { 0x1a, 0, 0, 0 }, { 0x2a, 0, 0, 0 } },
    "the force button reads its count, its info and its threshold")
  local threshold = control(force_result, "ranges", "force_threshold_0")
  h:assert_eq({ threshold.min, threshold.max, force_result.ranges.force_threshold_0 }, { 128, 512, 320 },
    "the threshold range is the button's own")
  reset(force, { frame(2, 0x3a, {}), frame(2, 0x2a, { 0x02, 0x00 }) })
  force_callbacks.set_range(force, "force_threshold_0", 900)
  h:assert_eq(requests(force, 2), { { 0x3a, 0, 0x02, 0x00 }, { 0x2a, 0, 0, 0 } },
    "a threshold is clamped to the button's range, written and read back")
  local _, stiff = open({ 0x19c0 }, { frame(2, 0x0a, { 1 }),
    frame(2, 0x1a, { 0x00, 0x00, 0x01, 0x00, 0x02, 0x00, 0x00, 0x80 }), frame(2, 0x2a, { 0x01, 0x00 }) })
  h:assert(control(stiff, "ranges", "force_threshold_0").read_only, "a button without the changeable bit is read-only")

  local mixed, mixed_result = open({ 0x2150, 0x4220 }, { wire_frame(0x11, 0xff, 0xff, 2, { 0x0a, 0x07 }),
    frame(3, 0x0a, { 0 }) })
  h:assert(mixed_result.ok and control(mixed_result, "booleans", "caps_lock") ~= nil
    and control(mixed_result, "booleans", "thumbwheel_invert") == nil,
    "a setting the device refuses is left out and the others stay")
  h:assert_eq(#requests(mixed, 3), 1, "the next setting is still read")
  new_feature_tests(h, { open = open, requests = requests, reset = reset, control = control, keys = keys,
    booleans = booleans, fails = fails, broadcast = broadcast, logged = logged })
  local quiet_status = plugin().read_status({})
  h:assert_eq({ quiet_status.ranges, quiet_status.choices }, { nil, nil }, "a device without settings reports none")
  log = original_log
end

return function(h)
  lighting_power_tests(h)
  receiver_pairing_tests(h)
  feature_decode_tests(h)
  discovery_tests(h)
  catch_all_tests(h)
  identity_tests(h)
  generic_path_tests(h)
  hidpp10_child_tests(h)
  bolt_tests(h)
  bolt_session_tests(h)
  mx_settings_tests(h)
  collectgarbage()

  local dev = h:open({ pid = 0xc0de, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),             -- ROOT -> FEATURE_SET index
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),             -- FEATURE_SET count
    report(0x11, 0xff, 0x02, 0x1a, { 0x10, 0x04 }),    -- UNIFIED_BATTERY
    report(0x11, 0xff, 0x01, 0x1a, { 73, 0, 0 }),      -- initial battery cache fill
  } })
  h:assert(dev:initialize(), "feature enumeration initializes")
  local writes = dev:writes()
  h:assert_eq(#writes, 4, "ROOT + FEATURE_SET count/item + capability cache fill")
  h:assert_eq(writes[1].data[1], 0x10, "ROOT lookup uses a short report")
  h:assert_eq(#writes[1].data, 7, "short report is padded to 7 bytes")
  h:assert_eq(writes[1].data[3], 0x00, "ROOT feature index")
  h:assert_eq(writes[1].data[4], 0x0a, "ROOT function with software id")
  h:assert_eq(writes[2].data[1], 0x11, "feature-index requests use a long report")
  h:assert_eq(#writes[2].data, 20, "long report is padded to 20 bytes")
  h:assert_eq(writes[3].data[4], 0x1a, "FEATURE_SET getFeature function with software id")

  local kernel_probe = h:open({ pid = 0xc0de, reads = {
    report(0x10, 0xff, 0x00, 0x01, { 4 }),
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x10, 0x04 }),
    report(0x11, 0xff, 0x01, 0x1a, { 73, 0, 0 }),
  } })
  h:assert(kernel_probe:initialize(), "a kernel ROOT reply during enumeration does not fail init")
  h:assert_eq(kernel_probe:writes()[2].data[3], 0x02,
    "the kernel's ROOT reply is not taken as the FEATURE_SET index")

  local waking_dev = silent_windows({ pid = 0xc095, reads = {
    PROBE_GAP, -- first ROOT attempt exhausts its empty read windows
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x1d, 0x4b }), -- WIRELESS_DEVICE_STATUS
  } })
  h:assert(waking_dev:initialize(), "cold G502 retries its initial ROOT lookup")
  h:assert_eq(#waking_dev:writes(), 4,
    "the unanswered ROOT lookup is repeated once before feature enumeration")
  h:assert_eq({ waking_dev:writes()[1].data[1], waking_dev:writes()[2].data[1] }, { 0x10, 0x10 },
    "an unanswered short request is repeated short, never switched to long")

  -- The same UNIFIED_BATTERY feature is queried using its enumerated runtime
  -- index.  It reports percentage directly and byte 3 signals charging.
  local battery_dev = h:open({ pid = 0xc0de, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x10, 0x04 }),
    report(0x11, 0xff, 0x01, 0x1a, { 73, 0, 1 }),
  } })
  h:assert(battery_dev:initialize(), "battery fixture initializes")
  local batteries = battery_dev:get_batteries()
  h:assert_eq(#batteries, 1, "unified battery produces one reading")
  h:assert_eq(batteries[1].level, 73, "unified battery percent")
  h:assert_eq(batteries[1].status, "charging", "unified battery charging state")

  local approximate_battery_dev = h:open({ pid = 0xc0de, reads = {
    report(0x10, 0xff, 0, 0x0a, { 2 }),
    report(0x11, 0xff, 2, 0x0a, { 1 }),
    report(0x11, 0xff, 2, 0x1a, { 0x10, 4 }),
    report(0x11, 0xff, 1, 0x1a, { 0, 4, 6 }),
  } })
  h:assert(approximate_battery_dev:initialize(), "approximate battery fixture initializes")
  local approximate_battery = approximate_battery_dev:get_batteries()[1]
  h:assert_eq(approximate_battery.level, 50, "unified battery falls back to its coarse level")
  h:assert_eq(approximate_battery.status, "unknown", "a battery thermal error is not reported as charging")

  local function voltage_battery(code, flags, mv)
    mv = mv or 4067
    local dev = h:open({ pid = 0xc0de, reads = {
      report(0x10, 0xff, 0, 0x0a, { 2 }),
      report(0x11, 0xff, 2, 0x0a, { 1 }),
      report(0x11, 0xff, 2, 0x1a, { code >> 8, code & 0xff }),
      report(0x11, 0xff, 1, 0x0a, { mv >> 8, mv & 0xff, flags }),
    } })
    h:assert(dev:initialize(), "voltage battery fixture initializes")
    return dev:get_batteries()
  end
  h:assert_eq(voltage_battery(0x1001, 0x80)[1].status, "charging",
    "battery voltage uses the charging flag instead of a magic status byte")
  h:assert_eq(voltage_battery(0x1001, 0)[1].status, "discharging",
    "battery voltage without charging flag discharges")
  h:assert_eq(voltage_battery(0x1f20, 3)[1].status, "charging", "ADC charging bit is decoded")
  h:assert_eq(voltage_battery(0x1f20, 1)[1].status, "discharging", "ADC discharging bit is decoded")
  h:assert_eq(#voltage_battery(0x1f20, 0), 0, "invalid ADC measurement does not publish a battery")
  for flags, expected in pairs({ [0x00] = "discharging", [0x80] = "charging", [0x88] = "charging",
      [0x90] = "charging", [0x81] = "full", [0x82] = "unknown", [0x83] = "unknown", [0x87] = "unknown" }) do
    h:assert_eq(voltage_battery(0x1001, flags)[1].status, expected,
      string.format("battery voltage flags 0x%02x are %s", flags, expected))
  end
  for flags, expected in pairs({ [0x07] = "full", [0x0f] = "unknown", [0x05] = "unknown" }) do
    h:assert_eq(voltage_battery(0x1f20, flags)[1].status, expected,
      string.format("ADC flags 0x%02x are %s", flags, expected))
  end
  h:assert_eq(voltage_battery(0x1001, 0, 4025)[1].level, 85, "voltage percent rounds up past the midpoint")
  h:assert_eq(voltage_battery(0x1001, 0, 4024)[1].level, 84, "voltage percent rounds down below the midpoint")

  -- ADJUSTABLE_DPI has an explicit list followed by a current-value query.
  -- Setting DPI must use function 0x30 and preserve sensor 0 in byte 5.
  local dpi_dev = h:open({ pid = 0xc0de, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x10, 0x04 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x22, 0x01 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0, 0x01, 0x90, 0x03, 0x20, 0, 0 }),
    report(0x11, 0xff, 0x02, 0x2a, { 0, 0x03, 0x20 }),
    report(0x11, 0xff, 0x01, 0x1a, { 73, 0, 0 }),
    report(0x11, 0xff, 0x02, 0x3a, {}),
  } })
  h:assert(dpi_dev:initialize(), "DPI fixture initializes")
  dpi_dev:set_dpi(800)
  local dpi_writes = dpi_dev:writes()
  h:assert_eq(dpi_writes[5].data[4], 0x1a, "DPI list uses function 0x10 with software id")
  h:assert_eq(dpi_writes[6].data[4], 0x2a, "DPI current uses function 0x20 with software id")
  h:assert_eq(dpi_writes[8].data[4], 0x3a, "DPI set uses function 0x30 with software id")
  h:assert_eq(dpi_writes[8].data[5], 0, "DPI set selects sensor zero")
  h:assert_eq(dpi_writes[8].data[6], 0x03, "DPI set high byte")
  h:assert_eq(dpi_writes[8].data[7], 0x20, "DPI set low byte")
  local dpi_status = dpi_dev:dpi_status()
  h:assert_eq(#dpi_status.available_dpis, 2, "DPI exposes the exact hardware value list")
  h:assert_eq(dpi_status.available_dpis[1], 400, "DPI list keeps its first exact point")
  h:assert_eq(dpi_status.available_dpis[2], 800, "DPI list keeps its second exact point")

  local default_dpi_dev = h:open({ pid = 0xc0de, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x22, 0x01 }),
    report(0x11, 0xff, 0x01, 0x1a, { 0, 0x01, 0x90, 0x03, 0x20, 0, 0 }),
    report(0x11, 0xff, 0xff, 0x01, { 0x1a, 0x02 }), -- stale get-list error
    report(0x11, 0xff, 0x01, 0x2a, { 0, 0, 0, 0x03, 0x20 }),
  } })
  h:assert(default_dpi_dev:initialize(), "stale errors from another function do not abort DPI reads")
  h:assert_eq(default_dpi_dev:dpi_status().current_dpi, 800,
    "zero current DPI uses the firmware default resolution")

  -- Full daemon state snapshots run every 250 ms. Onboard status must use the
  -- state populated during initialization instead of re-reading the directory
  -- and active-profile flash sectors on every serialization pass.
  local onboard_dev = h:open({ pid = 0xc0de, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x81, 0x00 }),
    report(0x11, 0xff, 0x01, 0x0a, { 1, 1, 0, 1, 1, 0, 2, 0, 16 }),
    report(0x11, 0xff, 0x01, 0x2a, { 1 }),
    report(0x11, 0xff, 0x01, 0x5a, { 0, 1, 1, 0 }),
    report(0x11, 0xff, 0x01, 0x4a, { 0, 1 }),
    report(0x11, 0xff, 0x01, 0x5a, { 0, 0, 0, 0 }),
  } })
  h:assert(onboard_dev:initialize(), "onboard-profile fixture initializes")
  onboard_dev:clear()
  onboard_dev:serialize()
  onboard_dev:serialize()
  h:assert_eq(#onboard_dev:writes(), 0,
    "state serialization serves cached onboard profiles without HID writes")

  local function onboard_reads(dev, active, enabled)
    local replies = {
      report(0x11, 0xff, 0x01, 0x0a, { 1, 1, 0, 1, 1, 5, 2, 0, 16 }),
      report(0x11, 0xff, 0x01, 0x2a, { 1 }),
      report(0x11, 0xff, 0x01, 0x5a, { 0, 1, enabled and 1 or 0, 0, 0xff, 0xff }),
      report(0x11, 0xff, 0x01, 0x4a, { active >> 8, active & 0xff }),
      report(0x11, 0xff, 0x01, 0x5a, { 1, 0, 0, 0x90, 1, 0x20, 3 }),
    }
    for _, reply in ipairs(replies) do dev:queue_read(reply) end
  end
  local flash_dev = h:open({ pid = 0xc0de, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x81, 0x00 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x22, 0x01 }),
  } })
  onboard_reads(flash_dev, 1, false)
  flash_dev:queue_read(report(0x11, 0xff, 0x02, 0x1a, { 0, 1, 0x90, 3, 0x20, 0, 0 }))
  flash_dev:queue_read(report(0x11, 0xff, 0x02, 0x2a, { 0, 3, 0x20 }))
  h:assert(flash_dev:initialize(), "flash editing fixture initializes")
  flash_dev:clear()
  onboard_reads(flash_dev, 0x0101, false)
  h:assert(not pcall(function() flash_dev:set_dpi_steps({ 400, 800 }) end),
    "editing a ROM profile must fail instead of overwriting its writable counterpart")
  h:assert_eq(#flash_dev:writes(), 5, "ROM DPI edit performs no flash write")

  flash_dev:clear()
  onboard_reads(flash_dev, 1, false)
  flash_dev:queue_read(report(0x11, 0xff, 0x01, 0x5a, { 1, 0, 0, 0x90, 1, 0x20, 3 }))
  flash_dev:set_dpi_steps({ 400, 800 })
  h:assert_eq(#flash_dev:writes(), 6, "unchanged DPI stages do not wear flash")

  flash_dev:clear()
  onboard_reads(flash_dev, 1, false)
  flash_dev:queue_read(report(0x11, 0xff, 0x01, 0x6a, {}))
  flash_dev:queue_read(report(0x11, 0xff, 0x01, 0x7a, {}))
  flash_dev:queue_read(report(0x11, 0xff, 0x01, 0x8a, {}))
  onboard_reads(flash_dev, 1, true)
  flash_dev:set_profile_enabled(1, true)
  local flash_writes = flash_dev:writes()
  h:assert_eq(#flash_writes, 13, "enabling a profile writes only its directory")
  h:assert_eq(flash_writes[6].data[4], 0x6a, "directory write begins after reading current state")
  h:assert_eq(flash_writes[6].data[6], 0, "profile enabling targets the directory sector")
  h:assert_eq(flash_writes[7].data[7], 1, "directory marks the existing profile enabled")
  flash_dev:clear()
  onboard_reads(flash_dev, 1, true)
  flash_dev:set_profile_enabled(1, true)
  h:assert_eq(#flash_dev:writes(), 5, "enabling an enabled profile is a flash no-op")

  flash_dev:clear()
  onboard_reads(flash_dev, 2, true)
  flash_dev:queue_read(report(0x11, 0xff, 0x01, 0x5a, { 1, 0, 0, 0x90, 1, 0x20, 3 }))
  h:assert(not pcall(function() flash_dev:set_dpi_steps({ 800, 400 }) end),
    "a profile outside the declared writable sectors is rejected before erase")
  h:assert_eq(#flash_dev:writes(), 6, "out-of-range sector never starts a flash write")

  flash_dev:clear()
  onboard_reads(flash_dev, 1, true)
  flash_dev:queue_read(report(0x11, 0xff, 1, 0x5a,
    { 1, 0, 0, 0x90, 1, 0x20, 3, 0, 0, 0, 0, 0, 0, 0x5a, 0, 0 }))
  flash_dev:queue_read(report(0x11, 0xff, 1, 0x6a, {}))
  flash_dev:queue_read(report(0x11, 0xff, 1, 0x7a, {}))
  flash_dev:queue_read(report(0x11, 0xff, 1, 0x8a, {}))
  onboard_reads(flash_dev, 1, true)
  flash_dev:set_dpi_steps({ 800, 400 })
  local changed_flash_writes = flash_dev:writes()
  h:assert_eq(#changed_flash_writes, 14, "changed DPI stages use one erase/write/commit transaction")
  h:assert_eq(changed_flash_writes[8].data[8], 0x20, "profile DPI uses little-endian values")
  h:assert_eq(changed_flash_writes[8].data[9], 3, "profile DPI preserves the requested stage order")
  h:assert_eq(changed_flash_writes[8].data[18], 0x5a, "DPI edit preserves unrelated profile bytes")

  local rom_directory_dev = h:open({ pid = 0xc0de, reads = {
    report(0x10, 0xff, 0, 0x0a, { 2 }),
    report(0x11, 0xff, 2, 0x0a, { 1 }),
    report(0x11, 0xff, 2, 0x1a, { 0x81, 0 }),
    report(0x11, 0xff, 1, 0x0a, { 1, 1, 0, 1, 1, 5, 2, 0, 16 }),
    report(0x11, 0xff, 1, 0x2a, { 1 }),
    report(0x11, 0xff, 1, 0x5a, {}), -- blank RAM directory
    report(0x11, 0xff, 1, 0x5a, { 1, 1, 1, 0, 0xff, 0xff }),
    report(0x11, 0xff, 1, 0x4a, { 1, 1 }),
    report(0x11, 0xff, 1, 0x5a, { 1, 0, 0, 0x90, 1, 0x20, 3 }),
  } })
  h:assert(rom_directory_dev:initialize(), "blank RAM directory falls back to ROM headers")
  local rom_state=rom_directory_dev:serialize()
  for _,cap in ipairs(rom_state.capabilities) do
    if cap.kind=="onboard_profiles" then
      h:assert_eq(cap.data.active_slot,0x101,"active ROM sector retains its full ID")
      h:assert_eq(cap.data.slots[1].index,0x101,"ROM slot retains its full ID")
      h:assert(cap.data.slots[1].read_only,"ROM slot is read-only")
    end
  end
  h:assert(not pcall(function() rom_directory_dev:set_profile_enabled(0x101,false) end),"ROM enable mutation is rejected")
  local rom_writes = rom_directory_dev:writes()
  h:assert_eq(rom_writes[7].data[5], 1, "directory fallback reads ROM bank 0x0100")
  h:assert_eq(rom_writes[9].data[5], 1, "ROM profile remains addressed in the ROM bank")

  local unsupported_onboard = h:open({ pid = 0xc0de, reads = {
    report(0x10, 0xff, 0, 0x0a, { 2 }),
    report(0x11, 0xff, 2, 0x0a, { 1 }),
    report(0x11, 0xff, 2, 0x1a, { 0x81, 0 }),
    report(0x11, 0xff, 1, 0x0a, { 2, 6, 0, 1, 1, 5, 2, 0, 16 }),
  } })
  h:assert(not pcall(function() unsupported_onboard:initialize() end),
    "unknown onboard memory layouts are not interpreted using the known flash format")
  h:assert_eq(#unsupported_onboard:writes(), 4, "unknown layout stops before reading profile sectors")

  -- A DPI change reads the onboard mode from the same cache. Re-reading it put
  -- a second exchange on the DPI-button path, and one late reply there aborted
  -- the DPI change before its own write ever went out.
  local host_dpi_dev = h:open({ pid = 0xc0de, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 3 }),
    report(0x11, 0xff, 0x03, 0x0a, { 2 }),
    report(0x11, 0xff, 0x03, 0x1a, { 0x81, 0x00 }),   -- ONBOARD_PROFILES
    report(0x11, 0xff, 0x03, 0x1a, { 0x22, 0x01 }),   -- ADJUSTABLE_DPI
    report(0x11, 0xff, 0x01, 0x0a, { 1, 1, 0, 1, 1, 0, 2, 0, 16 }),
    report(0x11, 0xff, 0x01, 0x2a, { 2 }),            -- host mode
    report(0x11, 0xff, 0x01, 0x5a, { 0, 1, 1, 0 }),
    report(0x11, 0xff, 0x01, 0x4a, { 0, 1 }),
    report(0x11, 0xff, 0x01, 0x5a, { 1,0,0,0x90,1,0x20,3 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0, 0x01, 0x90, 0x03, 0x20, 0, 0 }),
    report(0x11, 0xff, 0x02, 0x2a, { 0, 0x03, 0x20 }),
    report(0x11, 0xff, 0x02, 0x3a, {}),
  } })
  h:assert(host_dpi_dev:initialize(), "host-mode DPI fixture initializes")
  host_dpi_dev:clear()
  host_dpi_dev:set_dpi(400)
  local host_dpi_writes = host_dpi_dev:writes()
  h:assert_eq(#host_dpi_writes, 1, "a host-mode DPI change is one write")
  h:assert_eq(host_dpi_writes[1].data[4], 0x3a, "the write is setSensorDpi")

  local shift_dev = h:open({ pid = 0xc0de, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 3 }),
    report(0x11, 0xff, 0x03, 0x0a, { 2 }),
    report(0x11, 0xff, 0x03, 0x1a, { 0x81, 0x00 }),
    report(0x11, 0xff, 0x03, 0x1a, { 0x22, 0x01 }),
    report(0x11, 0xff, 0x01, 0x0a, { 1, 1, 0, 1, 1, 0, 2, 0, 16 }),
    report(0x11, 0xff, 0x01, 0x2a, { 1 }),            -- onboard mode
    report(0x11, 0xff, 0x01, 0x5a, { 0, 1, 1, 0 }),
    report(0x11, 0xff, 0x01, 0x4a, { 0, 1 }),
    report(0x11, 0xff, 0x01, 0x5a, { 1,0,0,0x90,1,0x20,3 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0, 0x01, 0x90, 0x03, 0x20, 0, 0 }),
    report(0x11, 0xff, 0x02, 0x2a, { 0, 0x03, 0x20 }),
    report(0x11, 0xff, 0x02, 0x3a, {}),
  } })
  h:assert(shift_dev:initialize(), "onboard-mode shift fixture initializes")
  shift_dev:clear()
  shift_dev:set_dpi(400)
  local shift_writes = shift_dev:writes()
  h:assert_eq(#shift_writes, 1, "an onboard-mode DPI change never touches the profile sector")
  h:assert_eq(shift_writes[1].data[4], 0x3a, "an onboard-mode DPI change is setSensorDpi")
  h:assert_eq(shift_dev:dpi_status().current_dpi,400,"momentary onboard DPI reports the sensor value")
  shift_dev:clear()
  shift_dev:queue_event(report(0x11,0xff,1,0x10,{1}))
  shift_dev:pump_events()
  h:assert_eq(shift_dev:dpi_status().current_dpi,800,"physical DPI event updates the current sensor value")
  h:assert_eq(shift_dev:dpi_status().current_index,1,"physical DPI event updates the selected stage")
  h:assert_eq(#shift_dev:writes(),0,"physical DPI notification uses its payload without USB reads")

  local lossy_dpi_dev = silent_windows({ reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x22, 0x01 }),
    report(0x11, 0xff, 0x01, 0x1a, { 0, 0x01, 0x90, 0x03, 0x20, 0, 0 }),
    report(0x11, 0xff, 0x01, 0x2a, { 0, 0x03, 0x20 }),
    GAP,
    report(0x11, 0xff, 0x01, 0x3a, {}),
  } })
  h:assert(lossy_dpi_dev:initialize(), "lossy DPI fixture initializes")
  lossy_dpi_dev:clear()
  lossy_dpi_dev:set_dpi(400)
  local lossy_writes = lossy_dpi_dev:writes()
  h:assert_eq(#lossy_writes, 2, "an unacknowledged setSensorDpi is resent once")
  h:assert_eq(lossy_writes[2].data[4], 0x3a, "the resend is setSensorDpi")
  h:assert_eq(lossy_dpi_dev:dpi_status().current, 400, "the acknowledged resend updates the DPI")

  -- A mode switch can take effect while its acknowledgement is lost during
  -- the transition. Confirm the live mode before retrying or surfacing the
  -- transport timeout.
  local mode_switch_dev = silent_windows({ reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x81, 0x00 }),
    report(0x11, 0xff, 0x01, 0x0a, { 1, 1, 0, 1, 1, 0, 2, 0, 16 }),
    report(0x11, 0xff, 0x01, 0x2a, { 1 }),
    report(0x11, 0xff, 0x01, 0x5a, { 0, 1, 1, 0 }),
    report(0x11, 0xff, 0x01, 0x4a, { 0, 1 }),
    report(0x11, 0xff, 0x01, 0x5a, { 0, 0, 0, 0 }),
    GAP,                                   -- setMode acknowledgement is lost
    report(0x11, 0xff, 0x01, 0x2a, { 2 }), -- getMode confirms it was applied
  } })
  h:assert(mode_switch_dev:initialize(), "mode-switch fixture initializes")
  mode_switch_dev:clear()
  mode_switch_dev:set_boolean("host_mode", true)
  local mode_switch_writes = mode_switch_dev:writes()
  h:assert_eq(#mode_switch_writes, 2, "lost setMode acknowledgement uses one read-back")
  h:assert_eq(mode_switch_writes[1].data[4], 0x1a, "host mode uses setMode")
  h:assert_eq(mode_switch_writes[2].data[4], 0x2a, "timed-out setMode reads mode back")

  local function spy_dev()
    local dev = h:open({ pid = 0xc0de, reads = {
      report(0x10, 0xff, 0x00, 0x0a, { 2 }),
      report(0x11, 0xff, 0x02, 0x0a, { 1 }),
      report(0x11, 0xff, 0x02, 0x1a, { 0x81, 0x10 }),
      report(0x11, 0xff, 0x01, 0x0a, { 11 }), -- physical buttons
      report(0x11, 0xff, 0x01, 0x3a, { 1, 2, 3, 4, 0, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), -- remap table
    } })
    h:assert(dev:initialize(), "spy button fixture initializes")
    dev:queue_read(report(0x11, 0xff, 0x01, 0x1a, {})) -- start spy
    for _ = 1, 3 do dev:queue_read(report(0x11, 0xff, 0x01, 0x4a, {})) end
    for _, cid in ipairs({ 2, 3, 13 }) do
      dev:set_button_mapping({ cid = cid, base = { type = "dpi_cycle", direction = "up" }, shifted = { type = "native" } })
    end
    return dev
  end
  local mapped_dev = spy_dev()
  local spy_init = mapped_dev:writes()
  local start_write
  for _, w in ipairs(spy_init) do if w.data[4] == 0x1a and w.data[3] == 0x01 then start_write = w end end
  h:assert(start_write and start_write.data[5] == 0, "spy start carries no payload")
  local table_write = spy_init[#spy_init]
  h:assert_eq(table_write.data[4], 0x4a, "spy remap table is written with function 0x40")
  h:assert_eq(table_write.data[5], 1, "unmapped left click keeps its HID button")
  h:assert_eq(table_write.data[10], 5, "unmapped G5 keeps HID button 5")
  h:assert_eq(table_write.data[14], 0, "remapped G8 (physical button 10) is suppressed")
  h:assert_eq(table_write.data[15], 0, "remapped G7 (physical button 11) is suppressed")
  local remap = mapped_dev:key_remap_status()
  h:assert_eq(#remap.buttons, 11, "a spy mouse exposes the buttons getNbButtons counts")
  h:assert_eq({ remap.buttons[1].label, remap.buttons[5].label }, { "Button 9", "Right Click" },
    "spy buttons keep the sparse physical ordering")

  -- Replacing one host action with another leaves the button suppressed and
  -- spying; it must not resend either and wait for a redundant acknowledgement.
  mapped_dev:clear()
  mapped_dev:queue_read(report(0x11, 0xff, 0x01, 0x4a, {}))
  mapped_dev:set_button_mapping({ cid = 1,
    base = { type = "media_key", key = "play" }, shifted = { type = "native" } })
  local g9_writes = mapped_dev:writes()
  h:assert_eq(#g9_writes, 1, "a new SPY mapping only rewrites the remap table")
  h:assert_eq(g9_writes[1].data[4], 0x4a, "a new SPY mapping writes the remap table")
  h:assert_eq(g9_writes[1].data[13], 0, "remapped G9 (physical button 9) is suppressed")
  mapped_dev:clear()
  mapped_dev:set_button_mapping({ cid = 1, base = { type = "macro", steps = {
    { kind = { kind = "key_down", key = 0x41 }, delay_after_ms = 0 },
    { kind = { kind = "key_up", key = 0x41 }, delay_after_ms = 0 },
  } }, shifted = { type = "native" } })
  h:assert_eq(#mapped_dev:writes(), 0,
    "replacing a SPY mapping does not redundantly re-enable global reporting")

  mapped_dev:clear()
  for _ = 1, 4 do mapped_dev:queue_read(report(0x11, 0xff, 0x01, 0x4a, {})) end
  mapped_dev:queue_read(report(0x11, 0xff, 0x01, 0x2a, {}))
  for _, cid in ipairs({ 1, 2, 3, 13 }) do
    mapped_dev:set_button_mapping({ cid = cid, base = { type = "native" }, shifted = { type = "native" } })
  end
  local unmap_writes = mapped_dev:writes()
  local last_table, stop = unmap_writes[#unmap_writes - 1], unmap_writes[#unmap_writes]
  h:assert_eq(stop.data[4], 0x2a, "clearing the last SPY mapping stops spying with function 0x20")
  h:assert_eq(stop.data[5], 0, "spy stop carries no payload")
  h:assert_eq(last_table.data[4], 0x4a, "clearing a SPY mapping rewrites the remap table")
  for i = 1, 16 do
    h:assert_eq(last_table.data[4 + i], ({ 1, 2, 3, 4, 0, 5 })[i] or 0,
      "remap table entry " .. i .. " returns to the device default")
  end

  -- A button mapped only on the shift layer keeps its native click on the
  -- normal layer; it is suppressed only while the global layer shift is held.
  local layer_dev = spy_dev()
  local function last_table()
    local writes = layer_dev:writes()
    return writes[#writes]
  end
  h:assert_eq(last_table().data[14], 0, "base-mapped G8 is suppressed")
  layer_dev:clear()
  layer_dev:set_button_mapping({ cid = 9, base = { type = "native" },
    shifted = { type = "media_key", key = "play" } })
  h:assert_eq(#layer_dev:writes(), 0, "a shift-only mapping leaves the normal left click untouched")
  layer_dev:queue_read(report(0x11, 0xff, 0x01, 0x4a, {}))
  layer_dev:key_remap_layer(true)
  h:assert_eq(last_table().data[4], 0x4a, "engaging the layer rewrites the remap table")
  h:assert_eq(last_table().data[5], 0, "left click is suppressed while the layer is held")
  h:assert_eq(last_table().data[14], 0, "G8 stays suppressed on the shift layer")
  layer_dev:queue_read(report(0x11, 0xff, 0x01, 0x4a, {}))
  layer_dev:key_remap_layer(false)
  h:assert_eq(last_table().data[5], 1, "releasing the layer restores the native left click")
  h:assert_eq(last_table().data[14], 0, "G8 stays suppressed after release")
  local writes_before = #layer_dev:writes()
  layer_dev:key_remap_layer(false)
  h:assert_eq(#layer_dev:writes(), writes_before, "an unchanged layer state writes nothing")

  -- Firmware ignores button divert while a mouse is in onboard mode, so remap
  -- only works in host mode. A mouse with ONBOARD_PROFILES must advertise that
  -- requirement and report the live mode so the UI can prompt the user.
  local function onboard_remap_dev(mode)
    return h:open({ pid = 0xc095, reads = {
      report(0x10, 0xff, 0x00, 0x0a, { 2 }),
      report(0x11, 0xff, 0x02, 0x0a, { 2 }),
      report(0x11, 0xff, 0x02, 0x1a, { 0x81, 0x00 }), -- ONBOARD_PROFILES
      report(0x11, 0xff, 0x02, 0x1a, { 0x81, 0x10 }), -- MOUSE_BUTTON_SPY
      report(0x11, 0xff, 0x01, 0x0a, { 1, 1, 0, 1, 1, 0, 2, 0, 16 }),
      report(0x11, 0xff, 0x01, 0x2a, { mode }),
      report(0x11, 0xff, 0x01, 0x5a, { 0, 1, 1, 0 }),
      report(0x11, 0xff, 0x01, 0x4a, { 0, 1 }),
      report(0x11, 0xff, 0x01, 0x5a, { 0, 0, 0, 0 }),
      report(0x11, 0xff, 0x02, 0x0a, { 11 }),
      report(0x11, 0xff, 0x02, 0x3a, { 1, 2, 3, 4, 0, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }),
    } })
  end
  local onboard_mode_dev = onboard_remap_dev(1)
  h:assert(onboard_mode_dev:initialize(), "onboard-mode mouse remap fixture initializes")
  local onboard_remap = onboard_mode_dev:key_remap_status()
  h:assert(onboard_remap.requires_host_mode, "onboard mouse requires host mode for remap")
  h:assert(not onboard_remap.host_mode_active, "onboard-mode mouse reports host mode inactive")
  onboard_mode_dev:queue_read(report(0x11, 0xff, 0x02, 0x1a, {}))
  onboard_mode_dev:queue_read(report(0x11, 0xff, 0x02, 0x4a, {}))
  onboard_mode_dev:set_button_mapping({ cid = 2,
    base = { type = "dpi_cycle", direction = "up" }, shifted = { type = "native" } })
  onboard_mode_dev:clear()
  onboard_mode_dev:queue_read(report(0x11, 0xff, 0x01, 0x1a, {}))
  onboard_mode_dev:queue_read(report(0x11, 0xff, 0x02, 0x1a, {}))
  onboard_mode_dev:queue_read(report(0x11, 0xff, 0x02, 0x4a, {}))
  onboard_mode_dev:set_boolean("host_mode", true)
  local restored_writes = onboard_mode_dev:writes()
  h:assert_eq(#restored_writes, 3, "host-mode restore re-arms cached button overrides")
  h:assert_eq(restored_writes[1].data[3], 1, "restore switches onboard mode first")
  h:assert_eq(restored_writes[2].data[3], 2, "restore then restarts button spying")
  h:assert_eq(restored_writes[2].data[4], 0x1a, "button spying restarts with function 0x10")
  h:assert_eq(restored_writes[3].data[4], 0x4a, "restore rewrites the remap table once")

  onboard_mode_dev:clear()
  onboard_mode_dev:queue_read(report(0x11, 0xff, 0x01, 0x1a, {}))
  local rearm_ok = pcall(function() onboard_mode_dev:set_boolean("host_mode", true) end)
  h:assert(not rearm_ok, "a failed button re-arm fails mode restoration")
  onboard_mode_dev:clear()
  onboard_mode_dev:queue_read(report(0x11, 0xff, 0x01, 0x1a, {}))
  onboard_mode_dev:queue_read(report(0x11, 0xff, 0x02, 0x1a, {}))
  onboard_mode_dev:queue_read(report(0x11, 0xff, 0x02, 0x4a, {}))
  onboard_mode_dev:set_boolean("host_mode", true)
  h:assert_eq(#onboard_mode_dev:writes(), 3,
    "retry retains desired mappings and re-arms reporting even when already in host mode")

  local host_mode_dev = onboard_remap_dev(2)
  h:assert(host_mode_dev:initialize(), "host-mode mouse remap fixture initializes")
  h:assert(host_mode_dev:key_remap_status().host_mode_active,
    "host-mode mouse reports host mode active")

  -- A LIGHTSPEED receiver uses HID++ 1.0 register reads at devnum 0xff to
  -- enumerate paired slots. The child receives slot 1 as its opaque key.
  local receiver = h:open({ pid = 0xc547, reads = {
    report(0x10, 0xff, 0x81, 0, {0x01,0x10,0x02}),
    report(0x10, 0xff, 0x80, 0, {0,9,0}),
    report(0x11, 0xff, 0x83, 0xb5, { 0x03, 0x4b, 0xa7, 0xd6, 0x46, 0x07, 0x02, 0x1a, 0xff, 0x02 }),
    report(0x10, 0xff, 0x80, 0x02, {}),
    report(0x10, 0xff, 0x81, 0x02, { 0, 1 }),
    report(0x11, 0xff, 0x83, 0xb5, { 0x30, 0, 0, 0x12, 0x34 }), -- stale bank reply
    report(0x11, 0xff, 0x83, 0xb5, { 0x20, 0, 0, 0x40, 0xb0, 0, 0, 0x01 }),
    report(0x10, 0xff, 0x83, 0xb5, { 0x30, 0xab, 0xcd, 0xef, 0x12 }),
  } })
  h:assert(receiver:initialize(), "receiver root initializes")
  h:assert_eq(receiver:writes()[1].data[3], 0x81, "receiver reads notification flags first")
  h:assert_eq(receiver:writes()[2].data,{0x10,0xff,0x80,0,0x01,0x19,0x02},
    "receiver adds wireless and software notifications without clearing other flags")
  h:assert_eq(receiver:writes()[3].data[5], 0x03, "receiver asks for its own information record")
  receiver:clear()
  local children = receiver:enumerate_controllers()
  h:assert_eq(#children, 1, "receiver enumerates one paired slot")
  h:assert_eq(children[1].id, "logitech-ABCDEF12", "receiver child shares the id of the wired device")
  h:assert_eq(children[1].device_type, "keyboard", "pairing-record kind identifies a keyboard")
  local receiver_writes = receiver:writes()
  h:assert_eq(receiver_writes[1].data[3], 0x81, "device count uses HID++ 1.0 short read")
  h:assert_eq(receiver_writes[2].data[3], 0x83, "receiver-info uses banked HID++ 1.0 read")
  h:assert_eq(receiver_writes[2].data[5], 0x20, "pairing info slot selector")
  h:assert_eq(receiver_writes[3].data[5], 0x30, "extended-pairing selector")
  local function slot_probes(writes)
    local n = 0
    for _, w in ipairs(writes) do
      if w.data[3] == 0x83 and w.data[5] >= 0x20 and w.data[5] <= 0x25 then n = n + 1 end
    end
    return n
  end
  h:assert_eq(slot_probes(receiver_writes), 2, "slot scan stops at the capacity the receiver reports")

  -- Receiver behavior is a device capability shared by the HID++ 1.x
  -- families, not a special case tied to the C547 LIGHTSPEED PID. The pairing
  -- record's kind nibble identifies devices unknown to the small WPID catalog.
  local unifying = h:open({ pid = 0xc52b, reads = {
    report(0x10, 0xff, 0x81, 0, {0,0,0}),
    report(0x10, 0xff, 0x80, 0, {0,9,0}),
    report(0x11, 0xff, 0x83, 0xb5, { 0x03, 0x12, 0x34, 0x56, 0x78 }),
    report(0x10, 0xff, 0x80, 0x02, {}),
    report(0x10, 0xff, 0x81, 0x02, { 0, 1 }),
    report(0x11, 0xff, 0x83, 0xb5, { 0x20, 0, 0, 0x12, 0x34, 0, 0, 0x02 }),
    report(0x11, 0xff, 0x83, 0xb5, { 0x30, 0x12, 0x34, 0x56, 0x78 }),
  } })
  h:assert(unifying:initialize(), "Unifying receiver root initializes")
  local unifying_children = unifying:enumerate_controllers()
  h:assert_eq(#unifying_children, 1, "Unifying receiver enumerates paired slot")
  h:assert_eq(unifying_children[1].device_type, "mouse", "pairing-record kind supplies device type")
  h:assert_eq(slot_probes(unifying:writes()), 6,
    "a receiver that withholds its slot count keeps the catalog value")

  local wireless_child = h:open({ key = "1", reads = {
    report(0x10, 0x01, 0x00, 0x1a, { 4, 5, 0x5a }), -- wake ping: live, protocol 4.5
    report(0x10, 0x01, 0x00, 0x0a, { 2 }),
    report(0x11, 0x01, 0x02, 0x0a, { 1 }),
    report(0x11, 0x01, 0x02, 0x1a, { 0x1d, 0x4b }), -- WIRELESS_DEVICE_STATUS
  } })
  h:assert(wireless_child:initialize(), "receiver child initializes")
  local child_writes = wireless_child:writes()
  h:assert_eq(#child_writes, 4, "receiver child init is ping plus the feature walk")
  h:assert_eq(child_writes[1].data[3], 0x00, "receiver child init opens with a ROOT request")
  h:assert_eq(child_writes[1].data[4], 0x1a, "wake ping uses getProtocolVersion with software id")
  h:assert_eq(child_writes[1].data[7], 0x5a, "wake ping carries the echo payload byte")
  h:assert_eq(wireless_child:connection_status().connection_type, "wireless", "receiver child reports wireless connection")

  local rate_dev = h:open({ pid = 0xc0de, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x80, 0x61 }),
    report(0x11, 0xff, 0x01, 0x1a, { 0, 0x09 }),
    report(0x11, 0xff, 0x01, 0x2a, { 3 }),
    report(0x11, 0xff, 0x01, 0x3a, {}),
  } })
  h:assert(rate_dev:initialize(), "report-rate fixture initializes")
  rate_dev:set_choice("report_rate", 1)
  local rate_writes = rate_dev:writes()
  h:assert_eq(rate_writes[6].data[4], 0x3a, "extended report-rate set function")
  h:assert_eq(rate_writes[6].data[5], 3, "report-rate writes advertised wire index")
  h:assert_eq({ rate_writes[5].data[4], rate_writes[5].data[5] }, { 0x2a, 0 },
    "a direct device reads its report rate for the wired connection")

  local rgb_dev = silent_windows({ reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x80, 0x71 }),
    report(0x11, 0xff, 0x01, 0x0a, { 0, 0, 1 }),
    report(0x11, 0xff, 0x01, 0x0a, { 0, 0, 0, 0, 1 }), -- one effect in zone 0
    report(0x11, 0xff, 0x01, 0x0a, { 0, 0, 0, 1 }),    -- static is slot 0
    report(0x11, 0xff, 0x01, 0x5a, {}),                 -- software control
    report(0x11, 0xff, 0x01, 0x5a, {}),                 -- reclaim before apply
    report(0x11, 0xff, 0x01, 0x1a, {}),                 -- static apply
  } })
  h:assert(rgb_dev:initialize(), "RGB-effects fixture initializes")
  rgb_dev:apply({ mode = "static", color = { r = 0x12, g = 0x34, b = 0x56 } })
  local rgb_writes = rgb_dev:writes()
  h:assert_eq(rgb_writes[8].data[4], 0x5a, "RGB-effects apply reclaims software control")
  h:assert_eq(rgb_writes[9].data[4], 0x1a, "RGB-effects static uses SetEffect function")
  h:assert_eq(rgb_writes[9].data[5], 0, "RGB-effects static zone")
  h:assert_eq(rgb_writes[9].data[7], 0x12, "RGB-effects red payload")
  h:assert_eq(rgb_writes[9].data[9], 0x56, "RGB-effects blue payload")
  h:assert_eq(rgb_writes[9].data[10], 0x64, "RGB-effects static timing preset")

  rgb_dev:clear()
  for _, r in ipairs(quiet({
    GAP,
    report(0x11, 0xff, 0x01, 0x5a, {}),
    report(0x11, 0xff, 0x01, 0x1a, {}),
  })) do rgb_dev:queue_read(r) end
  rgb_dev:apply({ mode = "static", color = { r = 1, g = 2, b = 3 } })
  local retry_writes = rgb_dev:writes()
  h:assert_eq(#retry_writes, 3, "an unanswered reclaim is retried before the apply")
  h:assert_eq(retry_writes[2].data[4], 0x5a, "the retry repeats the software-control request")
  h:assert_eq(retry_writes[3].data[4], 0x1a, "the apply follows the acknowledged reclaim")

  -- EQUALIZER reads its band count/range, frequencies and signed levels.  The
  -- writable custom curve must use function 0x30 with the mandatory 0x02
  -- prefix, mirroring the former native HID++ codec.
  local eq_dev = h:open({ pid = 0xc0de, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x83, 0x10 }),
    report(0x11, 0xff, 0x01, 0x0a, { 2, 12, 0, 0, 0 }),
    report(0x11, 0xff, 0x01, 0x1a, { 0, 0, 31, 0, 250 }),
    report(0x11, 0xff, 0x01, 0x2a, { 0xfb, 6 }),
    report(0x11, 0xff, 0x01, 0x3a, {}),
  } })
  h:assert(eq_dev:initialize(), "equalizer fixture initializes")
  local eq = eq_dev:get_equalizer()
  h:assert_eq(#eq.bands, 2, "equalizer exposes all bands")
  h:assert_eq(eq.bands[1].label, "31 Hz", "equalizer labels low frequencies")
  h:assert_eq(eq.bands[2].value, 6.0, "equalizer decodes signed band values")
  eq_dev:set_eq_bands({ -20, 7 })
  local eq_writes = eq_dev:writes()
  h:assert_eq(eq_writes[#eq_writes].data[4], 0x3a, "equalizer set uses function 0x30")
  h:assert_eq(eq_writes[#eq_writes].data[5], 0x02, "equalizer set carries custom prefix")
  h:assert_eq(eq_writes[#eq_writes].data[6], 0xf4, "equalizer set clamps to device db minimum")
  h:assert_eq(eq_writes[#eq_writes].data[7], 7, "equalizer set preserves valid values")
  h:assert_eq(eq_dev:get_equalizer().bands[1].value, -12.0, "successful EQ write updates cached value")
  h:assert(not pcall(function() eq_dev:set_eq_bands({ 0, 0 }) end), "failed EQ write surfaces")
  h:assert_eq(eq_dev:get_equalizer().bands[1].value, -12.0, "failed EQ write preserves cached value")

  -- The receiver answers for an absent child in its own HID++ 1.0 code space,
  -- where 0x08 is "unknown device" and not the feature-level "busy" a device
  -- would mean by it. Only the reply class separates them.
  local err_dev = h:open({ pid = 0xc0de, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x83, 0x10 }),
    report(0x11, 0xff, 0x01, 0x0a, { 2, 12, 0, 0, 0 }),
    report(0x11, 0xff, 0x01, 0x1a, { 0, 0, 31, 0, 250 }),
    report(0x11, 0xff, 0x01, 0x2a, { 0xfb, 6 }),
    report(0x10, 0xff, 0x8f, 0x01, { 0x3a, 0x08 }),
    report(0x10, 0xff, 0xff, 0x01, { 0x3a, 0x08 }),
  } })
  h:assert(err_dev:initialize(), "error-reply fixture initializes")
  err_dev:get_equalizer()
  local _, receiver_err = pcall(function() err_dev:set_eq_bands({ 0, 0 }) end)
  h:assert(tostring(receiver_err):match("0x08 %(unknown device%) from the receiver"),
    "a 0x8f reply decodes in the receiver's code space")
  local _, feature_err = pcall(function() err_dev:set_eq_bands({ 0, 0 }) end)
  h:assert(tostring(feature_err):match("0x08 %(busy%) from the device"),
    "a 0xff reply decodes in the feature code space")

  -- Effect table as reported by a PRO X TKL: Off, Static, Breathing,
  -- Color Cycle S (0x15), Color Wave S (0x16), Ripple S (0x17).
  local function tkl_effects_dev()
    return h:open({ pid = 0xc352, reads = {
      report(0x10, 0xff, 0x00, 0x0a, { 2 }),
      report(0x11, 0xff, 0x02, 0x0a, { 1 }),
      report(0x11, 0xff, 0x02, 0x1a, { 0x80, 0x71 }),
      report(0x11, 0xff, 0x01, 0x0a, { 0xff, 0, 1 }),
      report(0x11, 0xff, 0x01, 0x0a, { 0, 0, 0, 1, 6 }),
      report(0x11, 0xff, 0x01, 0x0a, { 0, 0, 0x00, 0x00 }),
      report(0x11, 0xff, 0x01, 0x0a, { 0, 1, 0x00, 0x01 }),
      report(0x11, 0xff, 0x01, 0x0a, { 0, 2, 0x00, 0x0a }),
      report(0x11, 0xff, 0x01, 0x0a, { 0, 3, 0x00, 0x15 }),
      report(0x11, 0xff, 0x01, 0x0a, { 0, 4, 0x00, 0x16 }),
      report(0x11, 0xff, 0x01, 0x0a, { 0, 5, 0x00, 0x17 }),
      report(0x11, 0xff, 0x01, 0x5a, {}),
      report(0x11, 0xff, 0x01, 0x5a, {}),
      report(0x11, 0xff, 0x01, 0x1a, {}),
    } })
  end
  local native_dev = tkl_effects_dev()
  h:assert(native_dev:initialize(), "native-effect fixture initializes")
  local tkl_effects = {}
  for _, effect in ipairs(native_dev:lighting_descriptor().native_effects or {}) do tkl_effects[effect.id] = effect end
  h:assert(tkl_effects.off and tkl_effects.breathing and tkl_effects.color_cycle
    and tkl_effects.color_wave and tkl_effects.ripple, "keyboard advertises every effect its firmware reports")
  h:assert(tkl_effects.decomposition == nil, "effects absent from the firmware table are not advertised")
  native_dev:clear()
  native_dev:apply({ mode = "native_effect", id = "ripple", params = {
    background = { r = 1, g = 2, b = 3 }, rate = 25, saturation = 50,
  } })
  local native_writes = native_dev:writes()
  h:assert_eq(native_writes[1].data[4], 0x5a, "native effect reclaims RGB software control")
  h:assert_eq(native_writes[2].data[4], 0x1a, "native effect uses RGB SetEffect")
  h:assert_eq(native_writes[2].data[5], 0, "native effect addresses the zone that reports it")
  h:assert_eq(native_writes[2].data[6], 5, "ripple selects the slot reporting Ripple S (0x17)")
  h:assert_eq(native_writes[2].data[7], 1, "native effect overlays background red")
  h:assert_eq(native_writes[2].data[9], 3, "native effect overlays background blue")
  h:assert_eq(native_writes[2].data[10], 127, "native effect scales saturation")
  h:assert_eq(native_writes[2].data[13], 0, "ripple S period high byte")
  h:assert_eq(native_writes[2].data[14], 25, "ripple S period low byte")
  h:assert_eq(native_writes[2].data[17], 0x01, "native effect applies without NV persistence")

  local wave_dev = tkl_effects_dev()
  h:assert(wave_dev:initialize(), "color-wave fixture initializes")
  wave_dev:clear()
  wave_dev:apply({ mode = "native_effect", id = "color_wave", params = {
    rate = 3000, direction = "center_out", brightness = 40, saturation = 100,
  } })
  local ww = wave_dev:writes()
  h:assert_eq(ww[2].data[6], 4, "color wave selects the slot reporting Color Wave S (0x16)")
  h:assert_eq(ww[2].data[8], 255, "color wave S saturation")
  h:assert_eq(ww[2].data[13], 0x0b, "color wave S period high byte")
  h:assert_eq(ww[2].data[14], 0xb8, "color wave S period low byte")
  h:assert_eq(ww[2].data[15], 40, "color wave S intensity")
  h:assert_eq(ww[2].data[16], 3, "color wave S direction byte")

  local mouse_rgb_dev = h:open({ pid = 0xc095, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x80, 0x71 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x80, 0x81 }),
    report(0x11, 0xff, 0x01, 0x0a, { 0, 0, 1 }),
    report(0x11, 0xff, 0x01, 0x0a, { 0, 0, 0, 0, 1 }),
    report(0x11, 0xff, 0x01, 0x0a, { 0, 0, 0, 1 }),
    report(0x11, 0xff, 0x03, 0x0a, { 0, 0, 0xfe, 0x01 }),
    report(0x11, 0xff, 0x03, 0x0a, { 0, 0 }),
    report(0x11, 0xff, 0x03, 0x0a, { 0, 0 }),
    report(0x11, 0xff, 0x02, 0x0a, { 0, 0, 0xfe, 0x01 }), -- firmware LEDs 1..8
    report(0x11, 0xff, 0x02, 0x0a, { 0, 0 }),
    report(0x11, 0xff, 0x02, 0x0a, { 0, 0 }),
    report(0x11, 0xff, 0x01, 0x5a, {}),
  } })
  h:assert(mouse_rgb_dev:initialize(), "G502 per-LED fixture initializes")
  mouse_rgb_dev:clear()
  local mouse_frame = {}
  for i = 1, 8 do
    mouse_frame[#mouse_frame + 1] = i
    mouse_frame[#mouse_frame + 1] = i + 10
    mouse_frame[#mouse_frame + 1] = i + 20
  end
  mouse_rgb_dev:write_frame("zone_0", mouse_frame)
  local mouse_writes = mouse_rgb_dev:writes()
  h:assert_eq(#mouse_writes, 3, "G502 frame uses two explicit batches plus commit")
  h:assert_eq(mouse_writes[1].data[4], 0x1a, "G502 pixmap uses SET_INDIVIDUAL")
  h:assert_eq(mouse_writes[2].data[4], 0x1a, "G502 second half uses SET_INDIVIDUAL")
  local addressed = {}
  for packet_index = 1, 2 do
    for offset = 5, 17, 4 do addressed[mouse_writes[packet_index].data[offset]] = true end
  end
  for id = 1, 8 do h:assert(addressed[id], "G502 pixmap explicitly addresses LED " .. id) end
  h:assert_eq(mouse_writes[3].data[4], 0x7a, "G502 explicit frame commits atomically")

  local fn_dev = h:open({ pid = 0xc352, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x40, 0xa3, 0, 0 }),
    report(0x11, 0xff, 0x01, 0x0a, { 0xff, 1, 0, 1 }),
  } })
  h:assert(fn_dev:initialize(), "fn-inversion fixture initializes")
  local fn_writes = fn_dev:writes()
  h:assert_eq(fn_writes[#fn_writes].data[5], 0xff, "fn-inversion get addresses the current host")
  fn_dev:clear()
  fn_dev:queue_read(report(0x11, 0xff, 0x01, 0x1a, { 0xff, 0, 0, 1 }))
  fn_dev:set_boolean("fn_inversion", false)
  local fn_set = fn_dev:writes()[#fn_dev:writes()]
  h:assert_eq(fn_set.data[4], 0x1a, "fn-inversion set uses function 0x10")
  h:assert_eq(fn_set.data[5], 0xff, "without HOSTS_INFO the set addresses the current host")
  h:assert_eq(fn_set.data[6], 0, "fn-inversion set carries the state second")

  local function multi_host_fn_dev()
    return h:open({ pid = 0xc352, reads = {
      report(0x10, 0xff, 0x00, 0x0a, { 2 }),
      report(0x11, 0xff, 0x02, 0x0a, { 3 }),
      report(0x11, 0xff, 0x02, 0x1a, { 0x40, 0xa3, 0, 0 }),
      report(0x11, 0xff, 0x02, 0x1a, { 0x00, 0x01, 0, 0 }),
      report(0x11, 0xff, 0x02, 0x1a, { 0x18, 0x15, 0, 0 }),
      report(0x11, 0xff, 0x01, 0x0a, { 0xff, 0, 0, 1 }),
    } })
  end
  local host_fn_dev = multi_host_fn_dev()
  h:assert(host_fn_dev:initialize(), "multi-host fn-inversion fixture initializes")
  host_fn_dev:clear()
  host_fn_dev:queue_read(report(0x11, 0xff, 0x03, 0x0a, { 0x01, 0, 3, 2 }))
  host_fn_dev:queue_read(report(0x11, 0xff, 0x01, 0x1a, { 2, 1, 0, 1 }))
  host_fn_dev:set_boolean("fn_inversion", true)
  local host_writes = host_fn_dev:writes()
  h:assert_eq({ host_writes[1].data[3], host_writes[1].data[4] }, { 0x03, 0x0a },
    "the set first reads the current host from HOSTS_INFO")
  h:assert_eq({ host_writes[2].data[4], host_writes[2].data[5], host_writes[2].data[6] }, { 0x1a, 2, 1 },
    "the set addresses the HOSTS_INFO host slot, never 0xff")
  local ignored_fn_dev = multi_host_fn_dev()
  h:assert(ignored_fn_dev:initialize(), "ignored fn-inversion fixture initializes")
  ignored_fn_dev:queue_read(report(0x11, 0xff, 0x03, 0x0a, { 0x01, 0, 3, 2 }))
  ignored_fn_dev:queue_read(report(0x11, 0xff, 0x01, 0x1a, { 2, 0, 0, 1 }))
  h:assert(not pcall(function() ignored_fn_dev:set_boolean("fn_inversion", true) end),
    "an echo that keeps the old state fails the write")

  -- Effect table as reported by a G502 X Plus: Off, Static, Breathing, Cycle.
  local function g502_effects_dev()
    return h:open({ pid = 0xc095, reads = {
      report(0x10, 0xff, 0x00, 0x0a, { 2 }),
      report(0x11, 0xff, 0x02, 0x0a, { 2 }),
      report(0x11, 0xff, 0x02, 0x1a, { 0x80, 0x71 }),
      report(0x11, 0xff, 0x02, 0x1a, { 0x80, 0x81 }),
      report(0x11, 0xff, 0x01, 0x0a, { 0xff, 0, 1 }),
      report(0x11, 0xff, 0x01, 0x0a, { 0, 0, 0, 1, 4 }),
      report(0x11, 0xff, 0x01, 0x0a, { 0, 0, 0x00, 0x00 }),
      report(0x11, 0xff, 0x01, 0x0a, { 0, 1, 0x00, 0x01 }),
      report(0x11, 0xff, 0x01, 0x0a, { 0, 2, 0x00, 0x0a, 0xc0, 0x01, 0x1e, 0x0b }),
      report(0x11, 0xff, 0x01, 0x0a, { 0, 3, 0x00, 0x03, 0xc0, 0x05, 0x03, 0xe0 }),
      report(0x11, 0xff, 0x03, 0x0a, { 0, 0, 0xfe, 0x01 }),
      report(0x11, 0xff, 0x03, 0x0a, { 0, 0 }),
      report(0x11, 0xff, 0x03, 0x0a, { 0, 0 }),
      report(0x11, 0xff, 0x02, 0x0a, { 0, 0, 0xfe, 0x01 }),
      report(0x11, 0xff, 0x02, 0x0a, { 0, 0 }),
      report(0x11, 0xff, 0x02, 0x0a, { 0, 0 }),
      report(0x11, 0xff, 0x01, 0x5a, {}),
      report(0x11, 0xff, 0x01, 0x5a, {}),
      report(0x11, 0xff, 0x01, 0x1a, {}),
    } })
  end
  local breathe_dev = g502_effects_dev()
  h:assert(breathe_dev:initialize(), "G502 effect-table fixture initializes")
  local advertised = {}
  for _, effect in ipairs(breathe_dev:lighting_descriptor().native_effects or {}) do advertised[effect.id] = true end
  h:assert(advertised.off and advertised.breathing and advertised.color_cycle,
    "G502 advertises firmware off, breathing and cycle")
  h:assert(not advertised.color_wave and not advertised.ripple,
    "G502 does not advertise wave or ripple, which its firmware lacks")
  breathe_dev:clear()
  breathe_dev:apply({ mode = "native_effect", id = "breathing", params = {
    color = { r = 0x10, g = 0x20, b = 0x30 }, rate = 5000, brightness = 0,
  } })
  local bw = breathe_dev:writes()
  h:assert_eq(bw[2].data[4], 0x1a, "breathing uses RGB SetEffect")
  h:assert_eq(bw[2].data[5], 0, "breathing addresses zone 0")
  h:assert_eq(bw[2].data[6], 2, "breathing selects the slot reporting effect 0x0A")
  h:assert_eq(bw[2].data[7], 0x10, "breathing red")
  h:assert_eq(bw[2].data[9], 0x30, "breathing blue")
  h:assert_eq(bw[2].data[10], 0x13, "breathing period high byte")
  h:assert_eq(bw[2].data[11], 0x88, "breathing period low byte")
  h:assert_eq(bw[2].data[13], 1, "breathing intensity never encodes zero")
  h:assert_eq(bw[2].data[17], 0x01, "breathing persist byte")

  local cycle_dev = g502_effects_dev()
  h:assert(cycle_dev:initialize(), "G502 cycle fixture initializes")
  cycle_dev:clear()
  cycle_dev:apply({ mode = "native_effect", id = "color_cycle", params = { rate = 10000, brightness = 60 } })
  local cw = cycle_dev:writes()
  h:assert_eq(cw[2].data[6], 3, "cycle selects the slot reporting effect 0x03")
  h:assert_eq(cw[2].data[12], 0x27, "cycle period high byte")
  h:assert_eq(cw[2].data[13], 0x10, "cycle period low byte")
  h:assert_eq(cw[2].data[14], 60, "cycle intensity")

  -- A real per-key keyboard fixture exercises the runtime keyboard topology
  -- (including the acronym's serde spelling) and the streaming frame encoder.
  local keyboard_dev = h:open({ pid = 0xc352, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 3 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x80, 0x71 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x10, 0x04 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x80, 0x81 }),
    report(0x11, 0xff, 0x01, 0x0a, { 0, 0, 1 }),
    report(0x11, 0xff, 0x01, 0x0a, { 0, 0, 0, 0, 1 }),
    report(0x11, 0xff, 0x01, 0x0a, { 0, 0, 0, 1 }),
    report(0x11, 0xff, 0x03, 0x0a,
      { 0, 0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0xfe, 0xff }),
    report(0x11, 0xff, 0x03, 0x0a, { 0, 1, 0, 0, 0, 0, 0x40, 0x0f }), -- media LEDs 150, 152..155
    report(0x11, 0xff, 0x03, 0x0a, { 0, 2 }),
    report(0x11, 0xff, 0x01, 0x5a, {}),
    report(0x11, 0xff, 0x02, 0x1a, { 73, 0, 0 }),       -- initial battery cache fill
    report(0x11, 0xff, 0x01, 0x5a, {}), -- reclaim before Paint apply
    report(0x11, 0xff, 0x01, 0x5a, {}), -- reclaim before first static apply
    report(0x11, 0xff, 0x01, 0x5a, {}), -- reclaim before repeated static apply
  } })
  h:assert(keyboard_dev:initialize(), "per-key TKL fixture initializes")
  local keyboard = keyboard_dev:keyboard_layout_status()
  h:assert(#keyboard.keys > 80, "keyboard layout exposes physical keys")
  local key_a, media_brightness
  for _, key in ipairs(keyboard.keys) do
    if key.led_id == 1 then key_a = key end
    if key.led_id == 150 then media_brightness = key end
  end
  h:assert(key_a and key_a.cell.id == "a", "firmware LED 1 maps to the A key")
  h:assert(media_brightness ~= nil, "keyboard layout includes Logitech media keys")
  h:assert_eq(media_brightness.cell.col, 0.0, "the first vendor key starts the row above the keys")
  h:assert_eq(#keyboard_dev:lighting_descriptor().channels[1].leds, 99,
    "the layout covers exactly the LEDs the firmware advertises")
  local keyboard_lighting = keyboard_dev:lighting_descriptor()
  local led_a
  for _, led in ipairs(keyboard_lighting.channels[1].leds) do if led.id == 1 then led_a = led end end
  h:assert(led_a ~= nil, "keyboard RGB descriptor contains firmware LED 1")
  h:assert(math.abs(led_a.x - ((key_a.cell.col + key_a.cell.w / 2) / 18)) < 0.0001,
    "keyboard RGB uses the native key x position")
  h:assert(math.abs(led_a.y - ((key_a.cell.row + 1.5) / 7)) < 0.0001,
    "keyboard RGB uses the native key y position")
  keyboard_dev:clear()
  local breathing = {}
  for _ = 1, #keyboard_lighting.channels[1].leds do
    breathing[#breathing + 1] = 10
    breathing[#breathing + 1] = 20
    breathing[#breathing + 1] = 30
  end
  keyboard_dev:write_frame("zone_0", breathing)
  local frame_writes = keyboard_dev:writes()
  h:assert_eq(#frame_writes, 2, "uniform per-key frame is one range plus commit")
  h:assert_eq(frame_writes[1].data[4], 0x5a, "per-key frame uses SET_RANGE")
  h:assert_eq(frame_writes[1].data[5], 1, "per-key range starts at first firmware LED")
  h:assert_eq(frame_writes[1].data[6], 155, "per-key range ends at last firmware LED")
  h:assert_eq(frame_writes[2].data[4], 0x7a, "per-key frame commits atomically")
  keyboard_dev:clear()
  local led_4_index
  for i, led in ipairs(keyboard_lighting.channels[1].leds) do
    if led.id == 4 then led_4_index = i end
  end
  h:assert(led_4_index ~= nil, "keyboard RGB descriptor contains firmware LED 4")
  local led_4_offset = (led_4_index - 1) * 3
  breathing[led_4_offset + 1] = 255
  breathing[led_4_offset + 2] = 0
  breathing[led_4_offset + 3] = 0
  keyboard_dev:write_frame("zone_0", breathing)
  local one_led = keyboard_dev:writes()
  h:assert_eq(#one_led, 2, "one changed LED is one range plus commit")
  h:assert_eq(one_led[1].data[5], 4, "single-LED update addresses its firmware LED")
  h:assert_eq(one_led[1].data[6], 4, "single-LED range contains only that LED")
  keyboard_dev:clear()
  keyboard_dev:apply({ mode = "per_led", channels = {
    zone_0 = { ["6"] = { r = 0x44, g = 0x55, b = 0x66 } },
  } })
  local paint = keyboard_dev:writes()
  h:assert_eq(#paint, 3, "Paint mode reclaims control, sends one individual packet, and commits")
  h:assert_eq(paint[1].data[4], 0x5a, "Paint mode reclaims RGB software control")
  h:assert_eq(paint[2].data[4], 0x1a, "Paint mode uses SET_INDIVIDUAL")
  h:assert_eq(paint[2].data[5], 6, "Paint mode preserves the firmware LED id")
  h:assert_eq(paint[2].data[6], 0x44, "Paint mode writes the selected red value")
  h:assert_eq(paint[2].data[7], 0x55, "Paint mode writes the selected green value")
  h:assert_eq(paint[2].data[8], 0x66, "Paint mode writes the selected blue value")
  h:assert_eq(paint[2].data[9], 6, "Paint mode pads with the same LED, never LED zero")
  h:assert_eq(paint[3].data[4], 0x7a, "Paint mode commits the sparse edit")

  keyboard_dev:clear()
  keyboard_dev:apply({ mode = "static", color = { r = 0xa7, g = 0x8b, b = 0xfa } })
  local first_static = keyboard_dev:writes()
  h:assert_eq(first_static[1].data[4], 0x5a, "static apply reclaims RGB software control")
  h:assert_eq(first_static[2].data[4], 0x5a, "static apply writes the frame as a range")
  keyboard_dev:clear()
  keyboard_dev:apply({ mode = "static", color = { r = 0xa7, g = 0x8b, b = 0xfa } })
  local repeated = keyboard_dev:writes()
  h:assert_eq(#repeated, #first_static, "re-applying the same colour writes the frame again")
  h:assert_eq(repeated[2].data[7], 0xa7, "repeated static apply carries the colour, not a no-op")

  -- On Windows a long request is written to the companion collection and a
  -- short one to the primary, but a reply is matched wherever it lands.  With a
  -- companion advertised, the short ROOT lookup routes to primary and the long
  -- FEATURE_SET calls to the companion.
  local comp_dev = h:open({ pid = 0xc0de, companion = true, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x10, 0x04 }),
  } })
  h:assert(comp_dev:initialize(), "companion fixture initializes")
  local comp_writes = comp_dev:writes()
  h:assert_eq(comp_writes[1].endpoint, "primary", "short ROOT lookup routes to the primary collection")
  h:assert_eq(comp_writes[1].data[1], 0x10, "ROOT lookup is a short report")
  h:assert_eq(comp_writes[2].endpoint, "companion", "long FEATURE_SET routes to the companion collection")
  h:assert_eq(comp_writes[2].data[1], 0x11, "FEATURE_SET count is a long report")

  -- The device-count register answers with a short report but the pairing
  -- records answer long; dispatch matches each reply by (devnum, sub) whatever
  -- collection carried it, so enumeration works across the split.
  local mixed_rx = h:open({ pid = 0xc547, companion = true, reads = {
    report(0x10, 0xff, 0x81, 0, {0,0,0}),
    report(0x10, 0xff, 0x80, 0, {0,9,0}),
    report(0x11, 0xff, 0x83, 0xb5, { 0x03, 0x4b, 0xa7, 0xd6, 0x46, 0x07, 0x02, 0x1a, 0xff, 0x02 }),
    report(0x10, 0xff, 0x80, 0x02, {}),
    report(0x10, 0xff, 0x81, 0x02, { 0, 1 }),
    report(0x11, 0xff, 0x83, 0xb5, { 0x20, 0, 0, 0x40, 0xb0 }),
    report(0x11, 0xff, 0x83, 0xb5, { 0x30, 0xab, 0xcd, 0xef, 0x12 }),
  } })
  h:assert(mixed_rx:initialize(), "mixed-collection receiver root initializes")
  local mixed_children = mixed_rx:enumerate_controllers()
  h:assert_eq(#mixed_children, 1, "receiver enumerates a slot from mixed short/long replies")
  h:assert_eq(mixed_children[1].id, "logitech-ABCDEF12", "child serial decoded from a long pairing reply")

  -- Unpairing leaves holes: slot 1 returns HID++1 INVALID_ADDRESS (0x09),
  -- while the mouse remains paired in slot 2. Enumeration must continue so
  -- the mouse stays registered and pairing_status remains available.
  local sparse_rx = h:open({ pid = 0xc547, reads = {
    report(0x10, 0xff, 0x81, 0, {0,0,0}),
    report(0x10, 0xff, 0x80, 0, {0,9,0}),
    report(0x11, 0xff, 0x83, 0xb5, { 0x03, 0x4b, 0xa7, 0xd6, 0x46, 0x07, 0x02, 0x1a, 0xff, 0x02 }),
    report(0x10, 0xff, 0x80, 0x02, {}),
    report(0x10, 0xff, 0x81, 0x02, { 0, 1 }),
    report(0x10, 0xff, 0x8f, 0x83, { 0xb5, 0x09 }),
    report(0x11, 0xff, 0x83, 0xb5, { 0x21, 0, 0, 0x40, 0x99, 0, 0, 0x02 }),
    report(0x11, 0xff, 0x83, 0xb5, { 0x31, 0x12, 0x34, 0x56, 0x78 }),
  } })
  h:assert(sparse_rx:initialize(), "sparse receiver root initializes")
  sparse_rx:clear()
  local sparse_children = sparse_rx:enumerate_controllers()
  h:assert_eq(#sparse_children, 1, "empty slot does not hide a later paired mouse")
  h:assert_eq(sparse_children[1].id, "logitech-12345678", "later-slot mouse keeps its identity")
  h:assert_eq(sparse_children[1].device_type, "mouse", "pairing-record kind identifies a mouse")
  local sparse_writes = sparse_rx:writes()
  h:assert_eq(sparse_writes[2].data[5], 0x20, "sparse scan probes empty slot 1")
  h:assert_eq(sparse_writes[3].data[5], 0x21, "sparse scan continues to paired slot 2")
  h:assert_eq(sparse_writes[4].data[5], 0x31, "sparse scan reads slot 2 extended identity")

  local function pairing_rx()
    local rx = h:open({ pid = 0xc547, reads = {
      report(0x10, 0xff, 0x81, 0, { 0, 0, 0 }),
      report(0x10, 0xff, 0x80, 0, { 0, 9, 0 }),
      report(0x11, 0xff, 0x83, 0xb5, { 0x03, 0x4b, 0xa7, 0xd6, 0x46, 0x07, 0x02 }),
      report(0x10, 0xff, 0x80, 0x02, {}),
    } })
    h:assert(rx:initialize(), "pairing event receiver initializes")
    rx:queue_event(report(0x10, 0xff, 0x4a, 0x01, { 0x00 }))
    local opened = rx:pump_events()
    h:assert_eq(#opened, 1, "pairing lock-open notification reaches the receiver root")
    h:assert(opened[1].state_changed, "pairing lock-open updates UI state")
    h:assert(not opened[1].children_changed, "opening pairing does not rescan children")
    rx:clear()
    return rx
  end
  local linked_rx = pairing_rx()
  linked_rx:queue_event(report(0x10, 0x02, 0x41, 0x04, { 0x02, 0x40, 0xb0 }))
  h:assert(linked_rx:pump_events()[1].children_changed, "a linked device rescans children")
  linked_rx:queue_event(report(0x10, 0xff, 0x4a, 0x00, { 0x00 }))
  local pairing_done = linked_rx:pump_events()
  h:assert(pairing_done[1].children_changed, "a pairing with a linked device requests child registration")
  h:assert_eq(linked_rx:writes()[#linked_rx:writes()].data, { 0x10, 0xff, 0x80, 0x02, 0x02, 0, 0 },
    "a completed pairing asks the receiver to rebroadcast its connections")
  local unlinked_rx = pairing_rx()
  unlinked_rx:queue_event(report(0x10, 0xff, 0x4a, 0x00, { 0x00 }))
  local unlinked_done = unlinked_rx:pump_events()
  h:assert(unlinked_done[1].state_changed, "a lock that closes leaves the listening state")
  h:assert(not unlinked_done[1].children_changed, "a lock that closes without a linked device registers nothing")
  h:assert_eq(#unlinked_rx:writes(), 0, "a lock that closes without a linked device sends nothing")

  -- G560 speaker: long-only HID++ 2.0 with the live feature table and replies.
  local function g560_dev()
    return h:open({ pid = 0x0a78, usage_page = 0xff43, usage = 0x0202, refused_report_ids = { 0x10 },
      reads = g560_reads() })
  end
  local g560 = g560_dev()
  h:assert(g560:initialize(), "G560 initializes through the standard HID++ path")
  h:assert_eq(g560:writes()[1].data[1], 0x11, "G560 ROOT lookup uses a long report")
  local g560_light = g560:lighting_descriptor()
  h:assert_eq(#g560_light.channels, 4, "G560 has four zones")
  local g560_names = {}
  for _, channel in ipairs(g560_light.channels) do g560_names[channel.id] = channel.name end
  h:assert_eq(g560_names.zone_2, "Left Side", "G560 zones are named from their location")
  local g560_effects = {}
  for _, effect in ipairs(g560_light.native_effects or {}) do g560_effects[effect.id] = true end
  h:assert(g560_effects.off and g560_effects.color_cycle and g560_effects.breathing,
    "G560 advertises its 0x8070 firmware effects")

  g560:clear()
  g560:queue_read(report(0x11, 0xff, 0x04, 0x8a, {}))
  for _ = 1, 4 do g560:queue_read(report(0x11, 0xff, 0x04, 0x3a, {})) end
  g560:apply({ mode = "static", color = { r = 255, g = 0, b = 128 } })
  local gw = g560:writes()
  h:assert_eq(gw[4].data[5], 2, "static writes zone 2 third")
  h:assert_eq(gw[4].data[6], 1, "static uses the slot reporting effect 0x01")
  h:assert_eq(gw[4].data[7], 255, "static red")
  h:assert_eq(gw[4].data[10], 0x02, "static carries the fixed-effect 0x02 parameter")

  g560:clear()
  g560:queue_read(report(0x11, 0xff, 0x04, 0x8a, {}))
  for _ = 1, 4 do g560:queue_read(report(0x11, 0xff, 0x04, 0x3a, {})) end
  g560:apply({ mode = "native_effect", id = "breathing", params = { color = { r = 1, g = 2, b = 3 }, rate = 3000, brightness = 70 } })
  gw = g560:writes()
  h:assert_eq(gw[2].data[3], 0x04, "native effect uses COLOR_LED_EFFECTS on a 0x8070 device")
  h:assert_eq(gw[2].data[4], 0x3a, "native effect uses setZoneEffect")
  h:assert_eq(gw[2].data[6], 4, "breathing selects the slot reporting effect 0x0A")
  h:assert_eq(gw[2].data[10], 0x0b, "breathing period high byte")
  h:assert_eq(gw[2].data[13], 70, "breathing intensity")

  local g560_eq = g560:get_equalizer()
  h:assert_eq(#g560_eq.bands, 10, "G560 EQ has ten bands")
  h:assert_eq(g560_eq.bands[1].min, -20.0, "G560 EQ minimum")
  h:assert_eq(g560_eq.presets[3].label, "FPS", "G560 profile presets are offered")
  h:assert_eq(g560_eq.selected_preset, 1, "a flat device curve selects the Flat preset")
  g560:clear()
  g560:queue_read(report(0x11, 0xff, 0x06, 0x3a, { 2 }))
  g560:set_eq_preset(2)
  h:assert_eq(g560:writes()[1].data, { 0x11, 0xff, 0x06, 0x3a, 0x02, 0, 0, 0xfa, 0xfb, 0xfd, 0xfe, 0xfd, 0xfd, 0xfb, 0xfa, 0, 0, 0, 0, 0 },
    "FPS preset writes its bands with the 0x02 prefix")
  h:assert_eq(g560:get_equalizer().selected_preset, 2, "preset selection is kept")
  g560:clear()
  g560:queue_read(report(0x11, 0xff, 0x06, 0x3a, { 2 }))
  g560:set_eq_bands({ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0 })
  h:assert_eq(g560:get_equalizer().selected_preset, 0, "custom bands select Custom")

  g560:clear()
  g560:queue_read(report(0x11, 0xff, 0x09, 0x1a, {}))
  g560:set_range("bass_tone", 101)
  h:assert_eq(g560:writes()[1].data, { 0x11, 0xff, 0x09, 0x1a, 100, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    "G560 bass_tone uses BASS_TONE and clamps to 100")

  g560:clear()
  g560:queue_read(report(0x11, 0xff, 0x08, 0x2a, {}))
  g560:set_range("brightness", 40)
  h:assert_eq(g560:writes()[1].data[6], 50, "G560 brightness snaps to its nearest accepted level")

  local g560_remap = g560:key_remap_status()
  h:assert_eq(#g560_remap.buttons, 1, "G560 exposes its G-key")
  h:assert_eq(g560_remap.buttons[1].label, "G1", "G560 G-key label")

  -- PRO X Wireless: ADC_MEASUREMENT 0x10 reports the auto power-off timer.
  local prox = h:open({ pid = 0x0aba, usage_page = 0xff43, usage = 0x0202, refused_report_ids = { 0x10 }, reads = {
    report(0x11, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x1f, 0x20 }),
    report(0x11, 0xff, 0x01, 0x1a, { 30 }),
  } })
  h:assert(prox:initialize(), "PRO X power-off fixture initializes")
  prox:clear()
  prox:queue_read(report(0x11, 0xff, 0x01, 0x2a, {}))
  prox:set_range("power_off_timer", 90)
  h:assert_eq(prox:writes()[1].data[4], 0x2a, "power-off timer set uses function 0x20")
  h:assert_eq(prox:writes()[1].data[5], 60, "power-off timer clamps to 60 minutes")

  -- A powered-off device is rejected, not failed, so the daemon re-registers it
  -- silently once it wakes. An off PRO X headset still enumerates through its
  -- dongle and only errors (0x05) once a read needs the headset itself; a
  -- receiver child that is off instead answers nothing at all. Neither may raise.
  local asleep_headset = h:open({ pid = 0x0aba, usage_page = 0xff43, usage = 0x0202, refused_report_ids = { 0x10 }, reads = {
    report(0x11, 0xff, 0x00, 0x0a, { 2 }),          -- ROOT -> FEATURE_SET index
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),          -- FEATURE_SET count
    report(0x11, 0xff, 0x02, 0x1a, { 0x83, 0x00 }), -- feature[1] = SIDETONE
    -- [report, devnum, 0xff, feature_idx=1, func_byte=0x01, err_code=0x05]
    report(0x11, 0xff, 0xff, 0x01, { 0x0a, 0x05 }),
  } })
  h:assert(not asleep_headset:initialize(), "an error reply rejects rather than fails init")

  -- A host can accept a short write for a collection that declares no short
  -- report and leave it unanswered, so the long-only collection is long from
  -- the first request.
  local long_collection = h:open({ pid = 0x0aba, usage_page = 0xff43, usage = 0x0202, reads = {
    report(0x11, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x83, 0x00 }),
    report(0x11, 0xff, 0xff, 0x01, { 0x0a, 0x05 }),
  } })
  long_collection:initialize()
  local long_collection_writes = long_collection:writes()
  h:assert_eq({ long_collection_writes[1].data[1], long_collection_writes[1].data[3],
    long_collection_writes[1].data[4] }, { 0x11, 0x00, 0x0a }, "the long-only collection sends ROOT long")
  local short_writes = 0
  for _, w in ipairs(long_collection_writes) do
    if w.data[1] ~= 0x11 then short_writes = short_writes + 1 end
  end
  h:assert_eq(short_writes, 0, "no short request is sent to the long-only collection")

  local silent_child = silent_windows({ key = "1", reads = { gap(12) } })
  h:assert(not silent_child:initialize(), "a device that answers nothing is rejected")
  local silent_child_writes = silent_child:writes()
  h:assert_eq(#silent_child_writes, 3, "a silent child gets three wake pings")
  for _, w in ipairs(silent_child_writes) do
    h:assert_eq(w.data[1], 0x10, "a sleeping child's timeout never switches it to long reports")
  end

  -- A zeroed ROOT record is a sleeping slot, not a featureless device.
  local zeroed_child = h:open({ key = "1", reads = {
    report(0x10, 0x01, 0x00, 0x1a, { 4, 5, 0x5a }), report(0x10, 0x01, 0x00, 0x0a, { 0 }),
    report(0x10, 0x01, 0x00, 0x1a, { 4, 5, 0x5a }), report(0x10, 0x01, 0x00, 0x0a, { 0 }),
    report(0x10, 0x01, 0x00, 0x1a, { 4, 5, 0x5a }), report(0x10, 0x01, 0x00, 0x0a, { 0 }),
  } })
  h:assert(not zeroed_child:initialize(), "a zeroed ROOT reply is rejected")

  -- ROOT resolves from the receiver's pairing cache, so a sleeping slot can get
  -- past the index lookup and zero the enumeration instead. Both shapes leave a
  -- table with no features and must be rejected, or the daemon registers the
  -- device with no capabilities and nothing ever re-initializes it.
  local empty_count_child = h:open({ key = "1", reads = {
    report(0x10, 0x01, 0x00, 0x1a, { 4, 5, 0x5a }),
    report(0x10, 0x01, 0x00, 0x0a, { 2 }), report(0x11, 0x01, 0x02, 0x0a, { 0 }),
    report(0x10, 0x01, 0x00, 0x1a, { 4, 5, 0x5a }),
    report(0x10, 0x01, 0x00, 0x0a, { 2 }), report(0x11, 0x01, 0x02, 0x0a, { 0 }),
    report(0x10, 0x01, 0x00, 0x1a, { 4, 5, 0x5a }),
    report(0x10, 0x01, 0x00, 0x0a, { 2 }), report(0x11, 0x01, 0x02, 0x0a, { 0 }),
  } })
  h:assert(not empty_count_child:initialize(), "a zeroed feature count is rejected")

  local zeroed_ids_child = h:open({ key = "1", reads = {
    report(0x10, 0x01, 0x00, 0x1a, { 4, 5, 0x5a }),
    report(0x10, 0x01, 0x00, 0x0a, { 2 }), report(0x11, 0x01, 0x02, 0x0a, { 1 }),
    report(0x11, 0x01, 0x02, 0x1a, { 0, 0 }),
    report(0x10, 0x01, 0x00, 0x1a, { 4, 5, 0x5a }),
    report(0x10, 0x01, 0x00, 0x0a, { 2 }), report(0x11, 0x01, 0x02, 0x0a, { 1 }),
    report(0x11, 0x01, 0x02, 0x1a, { 0, 0 }),
    report(0x10, 0x01, 0x00, 0x1a, { 4, 5, 0x5a }),
    report(0x10, 0x01, 0x00, 0x0a, { 2 }), report(0x11, 0x01, 0x02, 0x0a, { 1 }),
    report(0x11, 0x01, 0x02, 0x1a, { 0, 0 }),
  } })
  h:assert(not zeroed_ids_child:initialize(), "zeroed feature ids are rejected")

  -- The receiver can still zero a later feature reply once the slot has
  -- enumerated, such as the onboard-profile description; that is the same
  -- sleeping device, rejected so a connection event re-initializes it.
  local zeroed_onboard = h:open({ pid = 0xc0de, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x81, 0x00 }), -- ONBOARD_PROFILES
    report(0x11, 0xff, 0x01, 0x0a, {}),             -- zeroed getDescription
  } })
  h:assert(not zeroed_onboard:initialize(), "a zeroed onboard description is rejected")

  -- A sleeping slot can bounce the ping request back instead of answering it;
  -- the echo carries protocol version zero, which no live device reports.
  local echoed_child = h:open({ key = "1", reads = {
    report(0x10, 0x01, 0x00, 0x1a, { 0, 0, 0x5a }),
    report(0x10, 0x01, 0x00, 0x1a, { 0, 0, 0x5a }),
    report(0x10, 0x01, 0x00, 0x1a, { 0, 0, 0x5a }),
  } })
  h:assert(not echoed_child:initialize(), "a bounced ping echo is rejected")
  local echoed_writes = echoed_child:writes()
  h:assert_eq(#echoed_writes, 3, "a rejected ping is retried without starting the walk")
  h:assert_eq(echoed_writes[3].data[4], 0x1a, "every rejected attempt is the wake ping")

  -- An offline slot answers the ping with a HID++ 1.0 error relayed by the
  -- receiver: rejected immediately, without retrying the walk.
  local offline_child = h:open({ key = "1", reads = {
    report(0x10, 0x01, 0x8f, 0x00, { 0x1a, 0x09 }),
  } })
  h:assert(not offline_child:initialize(), "an offline slot's ping error rejects init")
  h:assert_eq(#offline_child:writes(), 1,
    "a receiver-reported offline slot is not retried and never walked")

  -- A paired device this plugin does not service (only classic BATTERY_STATUS
  -- 0x1000) that answers the ping is a real device: it keeps its
  -- connection-only registration instead of being mistaken for a sleeping slot.
  local office_child = h:open({ key = "1", reads = {
    report(0x10, 0x01, 0x00, 0x1a, { 4, 5, 0x5a }), -- wake ping: live
    report(0x10, 0x01, 0x00, 0x0a, { 2 }),
    report(0x11, 0x01, 0x02, 0x0a, { 1 }),
    report(0x11, 0x01, 0x02, 0x1a, { 0x10, 0x00 }), -- BATTERY_STATUS
  } })
  h:assert(office_child:initialize(), "an unserviced but real feature table initializes")
  h:assert_eq(office_child:connection_status().connection_type, "wireless",
    "unserviced receiver child keeps its connection capability")

  local windows_asleep_headset = h:open({ pid = 0x0aba, usage_page = 0xff43, usage = 0x0202, refused_report_ids = { 0x10 },
    write_error = "HID write error: hidapi error:" })
  h:assert(not windows_asleep_headset:initialize(),
    "a Windows HID write failure rejects a powered-off headset")

  -- A failure that is not the HID++ protocol answering is not an absent device
  -- and must still surface.
  local broken_dev = h:open({ pid = 0xc0de, reads = {} })
  h:assert(not pcall(function() return broken_dev:initialize() end),
    "a transport failure still fails initialization")

  -- A packet that arrives interleaved with a request must be handed to the
  -- event path, not dropped: the button notification queued before the ROOT
  -- feature reply is deferred, the request still completes, and once the
  -- device has enumerated its remap backend the deferred press is delivered
  -- via event(). It deliberately shares the requested feature/function and
  -- differs only by software id, pinning full-byte reply matching.
  local evt_dev = h:open({ pid = 0xc0de, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),                -- ROOT -> FEATURE_SET index 2
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),                -- FEATURE_SET count
    report(0x11, 0xff, 0x02, 0x1a, { 0x1b, 0x04 }),       -- feature[1] = REPROG_CONTROLS_V4
    report(0x11, 0xff, 0x01, 0x00, { 0, 0x38 }),          -- interleaved button press (swid 0)
    report(0x11, 0xff, 0x01, 0x0a, { 2 }),                -- reprog control count
    report(0x11, 0xff, 0x01, 0x1a, { 0, 0x38, 0, 0x38, 0x20, 0, 0 }), -- divertable cid 0x38
    report(0x11, 0xff, 0x01, 0x1a, { 0, 0x39, 0, 0x39, 0x08, 0, 0 }), -- Fn-sensitive only
  } })
  h:assert(evt_dev:initialize(), "event fixture initializes past an interleaved packet")
  h:assert_eq(#evt_dev:key_remap_status().buttons, 1, "Fn-sensitive controls are not assumed divertable")
  local pumped = evt_dev:pump_events()
  h:assert_eq(#pumped, 1, "deferred interleaved packet is delivered through event()")
  h:assert_eq(pumped[1].pressed[1], 0x38, "event() decodes the deferred button press")

  evt_dev:queue_read(report(0x11, 0xff, 0x01, 0x3a, {}))
  evt_dev:set_button_mapping({ cid = 0x38,
    base = { type = "dpi_cycle", direction = "up" }, shifted = { type = "native" } })
  local divert_writes = evt_dev:writes()
  h:assert_eq(divert_writes[#divert_writes].data[7], 0x03,
    "diversion enable includes the diverted-valid bit")
  evt_dev:queue_read(report(0x11, 0xff, 0x01, 0x3a, {}))
  evt_dev:set_button_mapping({ cid = 0x38,
    base = { type = "native" }, shifted = { type = "native" } })
  divert_writes = evt_dev:writes()
  h:assert_eq(divert_writes[#divert_writes].data[7], 0x02,
    "diversion disable includes the diverted-valid bit")

  -- A queued button release for an already-pressed control produces a release
  -- transition on the next pump.
  evt_dev:queue_event(report(0x11, 0xff, 0x01, 0x00, {}))
  local released = evt_dev:pump_events()
  h:assert_eq(#released, 1, "release notification produces an event() outcome")
  h:assert_eq(released[1].released[1], 0x38, "event() decodes the button release")

  local labeled_dev = h:open({ pid = 0xc0de, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 1 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x1b, 0x04 }),
    report(0x11, 0xff, 0x01, 0x0a, { 2 }),
    report(0x11, 0xff, 0x01, 0x1a, { 0x00, 0xe8, 0x00, 0xc8, 0x20, 0, 0 }),
    report(0x11, 0xff, 0x01, 0x1a, { 0x0f, 0xff, 0x00, 0x00, 0x20, 0, 0 }),
  } })
  h:assert(labeled_dev:initialize(), "label fixture initializes")
  local labeled = labeled_dev:key_remap_status().buttons
  h:assert_eq(labeled[1].label, "Volume Down", "controls are labeled by CID, not by task id")
  h:assert_eq(labeled[2].label, "Button 0x0FFF", "unknown CIDs fall back to their hex id")

  -- Onboard profile codec against a real G502 X Plus sector 0x0001.
  local PROFILE = halod.require("lib.hidpp2.profile")
  local function crc16(data)
    local crc = 0xffff
    for i = 1, #data do
      crc = crc ~ (data:byte(i) << 8)
      for _ = 1, 8 do
        crc = ((crc & 0x8000) ~= 0) and (((crc << 1) ~ 0x1021) & 0xffff) or ((crc << 1) & 0xffff)
      end
    end
    return crc
  end
  local hex = "0102002003b00440066009800cffffffff00ffffffffffffffffffff3c002c01"
    .. "8001000180010002800100048001000890070000800100109001000090020000"
    .. "900a00009003000090040000ffffffffffffffffffffffffffffffffffffffff"
    .. "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
    .. "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
    .. "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
    .. "ffffffffffffffffffffffffffffffff0f000000000000006400000f00000000"
    .. "000000640000100000000000000064000010000000000000006400000394fb"
  local raw = hex:gsub("..", function(x) return string.char(tonumber(x, 16)) end)
  h:assert_eq(#raw, 255, "fixture is one 255-byte sector")
  h:assert_eq(crc16(raw:sub(1, 253)), 0x94fb, "sector CRC is CRC-16/CCITT-FALSE")
  local parsed = PROFILE.parse(raw)
  h:assert_eq(parsed.report_rate, 1, "profile byte 0 is the report rate")
  h:assert_eq(parsed.dpi_default, 2, "default DPI index")
  h:assert_eq(PROFILE.dpi_steps(parsed), { 800, 1200, 1600, 2400, 3200 }, "DPI steps decode little-endian")
  h:assert_eq(parsed.power_save, 60, "power-save timeout")
  h:assert_eq(parsed.power_off, 300, "power-off timeout")
  h:assert_eq(parsed.buttons[1], { kind = "mouse", buttons = 1 }, "left click binding")
  h:assert_eq(parsed.buttons[5], { kind = "special", code = 7 }, "thumb binding is DPI shift")
  h:assert_eq(parsed.buttons[12], { kind = "disabled" }, "unused binding")
  h:assert_eq(parsed.shifted[1], { kind = "disabled" }, "empty G-shift layer")
  h:assert_eq(parsed.leds[1].id, 0x0f, "active LED record holds the signature effect")
  h:assert_eq(parsed.leds[3].id, 0x10, "power-saving LED record holds the inactive signature")
  local sig_active, sig_inactive = PROFILE.signature(parsed)
  h:assert_eq(sig_active, 0x0f, "signature effect detected")
  h:assert_eq(sig_inactive, 0x10, "paired inactive signature")
  h:assert_eq(PROFILE.serialize(parsed, crc16), raw, "parse/serialize round-trips a real sector byte for byte")

  for _, binding in ipairs({
    { kind = "disabled" }, { kind = "mouse", buttons = 0x0010 }, { kind = "key", modifiers = 0x02, key = 0x04 },
    { kind = "consumer", usage = 0x00e9 }, { kind = "special", code = 0x0a }, { kind = "macro", page = 3, offset = 0x20 },
  }) do
    h:assert_eq(PROFILE.decode_binding(PROFILE.encode_binding(binding)), binding,
      "binding round-trips: " .. binding.kind)
  end

  parsed.buttons[9] = { kind = "key", modifiers = 0, key = 0x2c }
  parsed.dpi[2], parsed.power_off = 1000, 600
  local edited = PROFILE.parse(PROFILE.serialize(parsed, crc16))
  h:assert_eq(edited.buttons[9], { kind = "key", modifiers = 0, key = 0x2c }, "edited binding persists")
  h:assert_eq(PROFILE.dpi_steps(edited)[2], 1000, "edited DPI step persists")
  h:assert_eq(edited.power_off, 600, "edited power-off timeout persists")
  h:assert_eq(edited.crc, crc16(PROFILE.serialize(parsed, crc16):sub(1, 253)), "edited sector carries a fresh CRC")

  -- Signature (Pulsar Point) on a G502 X Plus: advertised from the onboard
  -- profile's LED records and applied by rewriting them, then releasing LED
  -- control so the firmware plays the profile lighting.
  local function sector_replies(dev, index, data)
    local function chunk(offset)
      local out = {}
      for i = 1, 16 do out[i] = data:byte(offset + i) or 0 end
      dev:queue_read(report(0x11, 0xff, index, 0x5a, out))
    end
    local offset = 0
    while offset + 15 < #data do chunk(offset); offset = offset + 16 end
    if offset < #data then chunk(#data - 16) end
  end
  local directory = "  " .. string.rep("ÿ", 251)
  local function g502_onboard_reads(dev, data)
    dev:queue_read(report(0x11, 0xff, 0x01, 0x0a, { 1, 5, 1, 5, 2, 0x0b, 0x10, 0x00, 0xff, 0x0a, 4 }))
    dev:queue_read(report(0x11, 0xff, 0x01, 0x2a, { 2 }))
    sector_replies(dev, 0x01, directory)
    dev:queue_read(report(0x11, 0xff, 0x01, 0x4a, { 0, 1 }))
    sector_replies(dev, 0x01, data)
  end
  local sig_dev = h:open({ pid = 0xc095, reads = {
    report(0x10, 0xff, 0x00, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x0a, { 2 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x81, 0x00 }),
    report(0x11, 0xff, 0x02, 0x1a, { 0x80, 0x71 }),
  } })
  g502_onboard_reads(sig_dev, raw)
  for _, r in ipairs({
    report(0x11, 0xff, 0x02, 0x0a, { 0xff, 0, 1 }),
    report(0x11, 0xff, 0x02, 0x0a, { 0, 0, 0, 1, 4 }),
    report(0x11, 0xff, 0x02, 0x0a, { 0, 0, 0x00, 0x00 }),
    report(0x11, 0xff, 0x02, 0x0a, { 0, 1, 0x00, 0x01 }),
    report(0x11, 0xff, 0x02, 0x0a, { 0, 2, 0x00, 0x0a }),
    report(0x11, 0xff, 0x02, 0x0a, { 0, 3, 0x00, 0x03 }),
    report(0x11, 0xff, 0x02, 0x5a, {}),
  }) do sig_dev:queue_read(r) end
  h:assert(sig_dev:initialize(), "G502 onboard + RGB fixture initializes")
  local sig_effect
  for _, effect in ipairs(sig_dev:lighting_descriptor().native_effects or {}) do
    if effect.id == "signature" then sig_effect = effect end
  end
  h:assert(sig_effect and sig_effect.name == "Signature", "the profile's signature animation is a native effect")

  sig_dev:clear()
  sig_dev:queue_read(report(0x11, 0xff, 0x02, 0x5a, {}))
  g502_onboard_reads(sig_dev, raw)
  sig_dev:queue_read(report(0x11, 0xff, 0x01, 0x6a, {}))
  for _ = 1, 16 do sig_dev:queue_read(report(0x11, 0xff, 0x01, 0x7a, {})) end
  sig_dev:queue_read(report(0x11, 0xff, 0x01, 0x8a, {}))
  g502_onboard_reads(sig_dev, raw)
  sig_dev:queue_read(report(0x11, 0xff, 0x02, 0x5a, {}))
  sig_dev:apply({ mode = "native_effect", id = "signature", params = { brightness = 40 } })
  local sig_writes = sig_dev:writes()
  local written = {}
  for _, w in ipairs(sig_writes) do
    if w.data[3] == 0x01 and w.data[4] == 0x7a then
      for i = 5, 20 do written[#written + 1] = w.data[i] end
    end
  end
  h:assert_eq(#written, 256, "the whole profile sector is rewritten")
  h:assert_eq(written[0xd0 + 1], 0x0f, "active LED record keeps the signature effect")
  h:assert_eq(written[0xd0 + 9], 40, "active LED record carries the new brightness")
  h:assert_eq(written[0xe6 + 1], 0x10, "power-saving LED record keeps the inactive signature")
  local rewritten = string.char(table.unpack(written, 1, 255))
  h:assert_eq(crc16(rewritten:sub(1, 253)), (written[254] << 8) | written[255], "rewritten sector has a valid CRC")
  local release = sig_writes[#sig_writes]
  h:assert_eq(release.data[4], 0x5a, "signature releases RGB software control")
  h:assert_eq(release.data[5], 1, "software control set operation")
  h:assert_eq(release.data[6], 0, "software control flags cleared")

  local unlisted_rx = h:open({ pid = 0xc547, reads = {
    report(0x10, 0xff, 0x81, 0, {0,0,0}),
    report(0x10, 0xff, 0x80, 0, {0,9,0}),
    report(0x11, 0xff, 0x83, 0xb5, { 0x03, 0x4b, 0xa7, 0xd6, 0x46, 0x07, 0x02, 0x1a, 0xff, 0x02 }),
    report(0x10, 0xff, 0x80, 0x02, {}),
    report(0x10, 0xff, 0x81, 0x02, { 0, 1 }),
    report(0x11, 0xff, 0x83, 0xb5, { 0x20, 0x1b, 0x08, 0x40, 0xb7, 0x11, 0, 0x01 }),
    report(0x11, 0xff, 0x83, 0xb5, { 0x30, 0x68, 0x2f, 0xd5, 0xfd }),
    report(0x11, 0xff, 0x83, 0xb5, { 0x40, 9, 0x47, 0x39, 0x39, 0x39, 0x20, 0x58, 0x20, 0x4c, 0x53 }),
  } })
  h:assert(unlisted_rx:initialize(), "receiver with an unlisted child initializes")
  unlisted_rx:clear()
  local unlisted_children = unlisted_rx:enumerate_controllers()
  h:assert_eq(#unlisted_children, 1, "unlisted paired device is enumerated")
  h:assert_eq(unlisted_children[1].name, "Logitech G999 X LS",
    "an unlisted child is named from the receiver's pairing record")
  h:assert_eq(unlisted_children[1].device_type, "keyboard", "unlisted child keeps its paired kind")
  h:assert_eq(unlisted_rx:writes()[4].data[5], 0x40, "codename uses the slot's name selector")
  h:assert_eq(children[1].name, "Logitech HID++ Device",
    "a child whose pairing record has no name gets the generic one")

  local function discovered_keyboard_dev(first_page)
    local dev = h:open({ pid = 0xc547, key = "1", reads = {
      report(0x10, 0x01, 0x00, 0x1a, { 4, 5, 0x5a }),
      report(0x10, 0x01, 0x00, 0x0a, { 2 }),
      report(0x11, 0x01, 0x02, 0x0a, { 2 }),
      report(0x11, 0x01, 0x02, 0x1a, { 0x80, 0x71 }),
      report(0x11, 0x01, 0x02, 0x1a, { 0x80, 0x81 }),
      report(0x11, 0x01, 0x01, 0x0a, { 0, 0, 2 }),
      report(0x11, 0x01, 0x01, 0x0a, { 0, 0, 0, 0, 1 }),
      report(0x11, 0x01, 0x01, 0x0a, { 0, 0, 0, 1 }),
      report(0x11, 0x01, 0x01, 0x0a, { 1, 0, 0, 0, 1 }),
      report(0x11, 0x01, 0x01, 0x0a, { 1, 0, 0, 1 }),
      report(0x11, 0x01, 0x02, 0x0a, first_page),
      report(0x11, 0x01, 0x02, 0x0a, { 0, 1, 0, 0, 0, 0, 0, 0x7a, 0, 0, 0xf0, 0x1f, 0, 0, 0x04, 0 }),
      report(0x11, 0x01, 0x02, 0x0a, { 0, 2 }),
      report(0x11, 0x01, 0x01, 0x5a, {}),
    } })
    h:assert(dev:initialize(), "unlisted multi-zone per-key keyboard initializes")
    return dev
  end
  local function key_by_led(status)
    local out = {}
    for _, key in ipairs(status.keys) do out[key.led_id] = key end
    return out
  end

  local full_dev = discovered_keyboard_dev(
    { 0, 0, 0xfe, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff })
  local full_channels = full_dev:lighting_descriptor().channels
  h:assert_eq(#full_channels, 1, "per-key LEDs replace the firmware's coarse zones")
  h:assert_eq(#full_channels[1].leds, 126, "every advertised per-key LED is addressable")
  local full_keys = key_by_led(full_dev:keyboard_layout_status())
  h:assert_eq(full_keys[1].cell.id, "a", "usage-ordered LED 1 is the A key")
  h:assert_eq(full_keys[111].cell.id, "right_super", "modifier LEDs follow the usage order")
  h:assert_eq(full_keys[95].cell.id, "num0", "numpad LEDs select the full-size template")
  h:assert_eq(full_keys[97], nil, "the ANSI variant has no ISO extra key")
  h:assert_eq(full_keys[99], nil, "usage-range LEDs without a standard key stay unplaced")
  h:assert_eq(full_keys[153].cell.row, -1.5, "vendor LEDs sit in a row above the keys")
  h:assert_eq(full_keys[153].cell.col, 0.0, "vendor LEDs start at the left edge")
  h:assert_eq(full_keys[210].cell.col, 14.0, "vendor LEDs keep ascending LED order")
  local widest = 0
  for _, led in ipairs(full_channels[1].leds) do widest = math.max(widest, led.x) end
  h:assert(widest > 0.95 and widest <= 1, "full-size keys span the zone without leaving it")
  full_dev:clear()
  full_dev:queue_read(report(0x11, 0x01, 0x01, 0x5a, {}))
  full_dev:apply({ mode = "static", color = { r = 9, g = 8, b = 7 } })
  local full_static = full_dev:writes()
  h:assert_eq(full_static[2].data[3], 0x02, "static colour is written through per-key lighting")
  h:assert_eq(full_static[#full_static].data[4], 0x7a, "static colour ends with a per-key commit")

  local tkl_keys = key_by_led(discovered_keyboard_dev(
    { 0, 0, 0xfe, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0xfe, 0xff })
    :keyboard_layout_status())
  h:assert_eq(tkl_keys[79].cell.id, "up", "a keyboard without numpad LEDs uses the TKL template")
  h:assert_eq(tkl_keys[80], nil, "absent numpad LEDs produce no keys")
  h:assert_eq(tkl_keys[111].cell.col, 11.25, "TKL right-super keeps its bottom-row cell")
  h:assert_eq(tkl_keys[98].cell.id, "menu", "TKL menu key is placed explicitly")

  profile_management_tests(h)

  for _, family in ipairs(halod.require("lib.receivers").families) do
    for _, pid in ipairs(family.pids) do
      collectgarbage()
      local rx = h:open({ pid = pid, reads = { report(0x10, 0xff, 0x81, 0x00, { 0, 0x09, 0 }) } })
      h:assert(rx:initialize(), string.format("receiver 0x%04x has its own device entry", pid))
      local state, pairing = rx:serialize(), nil
      for _, cap in ipairs(state.capabilities or {}) do
        if cap.kind == "pairing" then pairing = cap.data end
      end
      h:assert_eq({ state.device_type, state.model, pairing and pairing.max_slots },
        { "dongle", family.name, family.slots_by_pid and family.slots_by_pid[pid] or family.slots },
        string.format("receiver 0x%04x is a %s dongle offering its pairing slots", pid, family.name))
    end
  end

  keyboard_binding_tests(h)
end
