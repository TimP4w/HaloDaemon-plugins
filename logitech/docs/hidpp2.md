# HID++ 2.0 - feature protocol

The modern, **feature-enumerated** half of [HID++](protocol.md). A device exposes a table of *features* identified by 16-bit codes; each present feature is assigned a runtime *index* discovered through the ROOT feature (`0x0000`) before any call. Used by current mice, keyboards and headsets.

Code: [`lib/hidpp2.lua`](../lib/hidpp2.lua) holds the feature table and the battery, audio, report-rate, DPI and keyboard codecs; lighting, onboard profiles, profile management, key remapping and the settings of [section 4](#4-settings---v2settings) that name a module live in [`lib/hidpp2/`](../lib/hidpp2). See [protocol.md](protocol.md) for the shared frame format.

**Credits:** Solaar (GPL-2.0-or-later): `hidpp20.py`, `settings_templates.py`, `settings_validator.py` by Daniel Pavel and contributors.

---

## Packet shape

A feature call is a **long (20-byte) report** (`build_packet`, see [protocol.md](protocol.md)); only a ROOT call rides a short report (§1):

```
byte 0     0x11               report ID (HIDPP_LONG; 0x10 for a short ROOT call)
byte 1     dd                 device number (1–6 wireless via receiver; 0xFF wired direct)
byte 2     fi                 feature index (resolved via ROOT; 0 = ROOT itself)
byte 3     func | swid        function high-nibble | software-id (always 0xA) → e.g. 0x3A
byte 4…    params, zero-padded to 20 bytes
```

This is the shape behind every `11 dd fi <func> ··` template in the tables below.

---

## 1. Function + software-ID byte (byte 3)

Every 2.0 function byte is `function | software_id`, where the function occupies the **high nibble** (`0x00`, `0x10`, `0x20`, … `0xF0`) and the software ID the low nibble. HaloDaemon uses a **fixed software ID of 0xA**, so function `0x30` is sent as byte 3 = `0x3A`, function `0x00` as `0x0A`. The device echoes the same byte, letting the host correlate replies. Software ID 1 belongs to the kernel's `hid-logitech-hidpp` driver, which probes a device on connect; ROOT replies do not echo the requested feature, so sharing its ID would hand the plugin the kernel's answers. (`request` takes the high-nibble byte and stamps the software ID.)

In the tables below, outgoing byte templates are the full report as `build_packet` emits it: `dd` = device number, `fi` = feature index (resolved via ROOT), `··` = zero padding. So a function shown as `0x30` is sent with byte 3 = `0x3A`.

**Short vs long selection.** A request is **short** (`0x10`, 7 bytes) only when *both* the feature index is `0` and the payload is ≤ 3 bytes; in practice only ROOT calls. Every other feature has a non-zero index and always uses **long** (`0x11`, 20 bytes). A long-only collection (usage page `0xFF43` / usage `0x0202`) routes ROOT onto long too; see [protocol.md](protocol.md).

---

## 2. Feature discovery

> **Required sequence (all 2.0 calls):** resolve the feature's index via ROOT *before* any call to it.

### ROOT (`0x0000`) - fixed index 0

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getFeature (`0x00`) | `10 dd 00 01 <code_hi> <code_lo> 00` | feature code (BE u16) | reply byte 0 = runtime index, `0` = absent. Sent short (fi=0, ≤3 params). |

Resolving ADJUSTABLE_DPI (`0x2201`) on device `0x01`: send `10 01 00 01 22 01 00`; the reply's byte 0 is the index (e.g. `04`), used as byte 2 (`fi`) in every later call to that feature.

A receiver child is pinged with ROOT getProtocolVersion before anything else. A child that answers it with a HID++ 1.0 `0x8F` error, sub-ID echo `0x00`, code `0x01` speaks only HID++ 1.0 and is published without a feature walk ([HID++ 1.0](hidpp1.md) §4).

### FEATURE_SET (`0x0001`) - full enumeration

`enumerate_features` resolves FEATURE_SET via ROOT, reads its count, then calls `getFeatureId` for each index, building the whole `code → index` map at discovery. Each feature's version is kept in `dev.hidpp.versions[code]`; `feature_version_at_least(dev, code, version)` gates a function that a later feature version added.

Each entry is asked up to four times while unanswered; an error reply is final. The reply carries no echo of the index it answers, so a late reply to an earlier entry has the same header as the next request. Feature codes are unique in a table, so a reply naming a code already recorded at another index is such a late reply and is passed over.

A receiver answers for a sleeping slot with a zeroed record rather than an error, and it can serve the ROOT index from its pairing cache while the device itself is unreachable — so the zeros surface at the count or at the ids instead. Every device that answers ROOT reports FEATURE_SET itself in the table, so an enumeration that yields no feature means the device is asleep and the whole discovery is rejected.

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getCount (`0x00`) | `11 dd fi 01 ··` | none | reply byte 0 = feature count |
| getFeatureId (`0x10`) | `11 dd fi 11 <index> ··` | table index | reply bytes 0–1 = feature code (BE), byte 2 = feature flags, byte 3 = feature version |

### Feature codes

ROOT `0x0000`, FEATURE_SET `0x0001`, DEVICE_INFORMATION `0x0003`, DEVICE_NAME `0x0005`, DEVICE_FRIENDLY_NAME `0x0007`, BATTERY_VOLTAGE `0x1001`, UNIFIED_BATTERY `0x1004`, WIRELESS_DEVICE_STATUS `0x1D4B`, ADC_MEASUREMENT `0x1F20`, HIRES_WHEEL `0x2121`, ADJUSTABLE_DPI `0x2201`, FN_MULTI_HOST `0x40A3`, HOSTS_INFO `0x1815`, KEYBOARD_LAYOUT_2 `0x4540`, REPROG_CONTROLS_V4 `0x1b04`, BRIGHTNESS_CONTROL `0x8040`, REPORT_RATE `0x8060`, EXT_REPORT_RATE `0x8061`, RGB_EFFECTS `0x8071`, PER_KEY_LIGHTING_V2 `0x8081`, GKEY `0x8010`, ONBOARD_PROFILES `0x8100`, MOUSE_BUTTON_SPY `0x8110`, SIDETONE `0x8300`, EQUALIZER `0x8310`. PROFILE_MANAGEMENT `0x8101`, FULL_KEY_CUSTOMIZATION `0x1b05`, CONTROL_LIST `0x1b10`, PERSISTENT_REMAPPABLE_ACTION `0x1c00`, LED_CONTROL `0x1300`, ILLUMINATION `0x1990`, THUMBWHEEL `0x2150`, SOLAR_DASHBOARD `0x4301`, GESTURE_2 `0x6501`.

### DEVICE_INFORMATION (`0x0003`)

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getDeviceInfo (`0x00`) | `11 dd fi 01 ··` | none | reply byte 0 entity count; 1–4 unit ID; 6 transports (bit 3 USB, 2 eQuad, 1 BTLE, 0 Bluetooth); 7–12 model IDs; 13 extended model ID (v2+); 14 capabilities, bit 0 = serial number available (v4+) |
| getFwInfo (`0x10`) | `11 dd fi 11 <entity> ··` | entity | reply byte 0 type; 1–3 ASCII prefix; 4–5 version; 6–7 build; 8 bit 0 active (not read) |
| getSerialNumber (`0x20`) | `11 dd fi 21 ··` | none | reply bytes 0–11 = serial, ASCII (not read) |

The plugin keeps the unit ID (8 hex digits; all-zero and all-`FF` mean unset) in `dev.hidpp.unit_id`; it keys the feature-table cache below and the remembered SmartShift values.

**Feature-table cache.** Each walked table is kept under the device's unit ID for the life of the Lua VM. Receiver children share their receiver's VM, so a child that sleeps and wakes is initialized against the cache: after the wake ping, one ROOT lookup of `0x0003` and one getDeviceInfo; when the unit ID is known and `0x0003` sits at the same index, the stored table is used and FEATURE_SET is not walked. A different unit ID, or no `0x0003`, walks the table as usual. A device reached without a receiver gets a new VM each time it is opened, so its table is walked on every open.

### WIRELESS_DEVICE_STATUS (`0x1D4B`)

Read-only V0 feature with **no getter**; the only payload is the device-initiated broadcast event (address `0x00`). `parse_wireless_status` decodes `data[0]` = status (`1` = reconnected), `data[1]` = request (`1` = host should reload config), `data[2]` = opaque reason. `handle_wireless_status_notif` gates on the feature index like `handle_fn_inversion_notif`; `reconcile_feature_notification` records the last event into device state (informational, surfaced in the Info tab); it does **not** trigger reinit.

### DEVICE_NAME (`0x0005`) / DEVICE_FRIENDLY_NAME (`0x0007`)

`read_name` reads func `0x00` (name length) then func `0x10` + offset for up to 16 chars per chunk until the length is reached. DEVICE_FRIENDLY_NAME (`0x0007`) uses the same length-then-chunk shape, but its chunk reply **echoes the offset in byte 0**, so it copies from `reply[1..]`. The marketing name from `0x0005` is the device's model name whenever the device has it; `0x0007` names only a device without `0x0005`. The name the operating system gives the node (Windows calls a Bluetooth mouse "Mouse") is never used.

**Device type.** `0x0005` func `0x20` getDeviceType returns the type in byte 0, returned from `initialize` as `device_type`:

| Value | Type | Value | Type |
|-------|------|-------|------|
| 0 keyboard, 2 numpad | `keyboard` | 7 receiver | `dongle` |
| 3 mouse, 4 trackpad, 5 trackball | `mouse` | 8 headset | `headset` |
| 1 remote, 6 presenter, 9–13, 15–19 | `other` | 14 speaker | `speaker` |

Any other value is logged once and no type is returned, so the manifest type stays. A device without `0x0005` keeps the manifest type; a receiver initializes as `dongle`.

---

## 3. Battery

`Hidpp20::battery_source` resolves the source in priority order (UNIFIED preferred), then `read_battery` decodes it.

### UNIFIED_BATTERY (`0x1004`) - percentage

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getStatus (`0x10`) | `11 dd fi 11 ··` | none | reply `[level, coarse level, status, …]`: byte 0 = percent (zero uses the coarse level in byte 1); byte 2 status: `0` discharging, `1` charging, `2` charging nearly full, `3` full, `4` slow charging, `5`–`7` battery errors |

Status `0` is published as discharging, `1`, `2` and `4` as charging, `3` as full, `5`–`7` as unknown; a status above `7`, or a zero percent with a coarse level other than `1`/`2`/`4`/`8`, is logged once.

### BATTERY_STATUS (`0x1000`) - discharge level

Read only when UNIFIED_BATTERY is absent.

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getBatteryLevelStatus (`0x00`) | `11 dd fi 01 ··` | none | reply `[level, next level, status]`; status `0` discharging, `1` recharging, `2` almost full, `3` full, `4` slow recharge, `5` invalid battery, `6` thermal error, `7` other |

Status `0` is published as discharging with the level, `1`, `2` and `4` as charging, `3` as full at 100 %, `5`–`7` as unknown; a status above `7` is logged once. A level of `0` outside discharging is no reading. A function `0x00` report with software ID 0 announces a change and is re-read.

### ADC_MEASUREMENT (`0x1F20`) / BATTERY_VOLTAGE (`0x1001`) - cell voltage

LIGHTSPEED headsets report a **cell voltage**, not a percentage (the PRO X `0x0ABA` advertises only ADC_MEASUREMENT).

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getVoltage (`0x00`) | `11 dd fi 01 00 ··` | `[0x00]` | reply: BE-u16 mV in bytes 0–1; byte 2 flags (below) |

Flags, as decoded by the kernel's `hid-logitech-hidpp`:

| Feature | Flags | Published status |
|---------|-------|------------------|
| BATTERY_VOLTAGE | bit 7 clear | discharging |
| BATTERY_VOLTAGE | bit 7 set, bits 0–2 = `0` (bits 3/4 fast/slow) | charging |
| BATTERY_VOLTAGE | bit 7 set, bits 0–2 = `1` (charge complete) | full |
| BATTERY_VOLTAGE | bit 7 set, bits 0–2 = `2` (charge fault) or `3`–`7` | unknown |
| ADC_MEASUREMENT | bit 0 clear | no reading (headset not linked) |
| ADC_MEASUREMENT | `0x01` / `0x03` / `0x07` | discharging / charging / full (charge complete) |
| ADC_MEASUREMENT | any other value | unknown |

`voltage_percent` maps mV → 0–100% by piecewise-linear interpolation over Solaar's discharge curve, rounded to the nearest percent. A `0` mV reading means the headset is **asleep** (dongle on, earcups off); the same condition makes SIDETONE/EQUALIZER reads return `logitech_internal` (`0x05`); all are treated as "not yet available" and the 30 s battery poll retries. The two voltage features share this exact reply layout.


**Auto power-off timer** (LIGHTSPEED headsets, ADC_MEASUREMENT): function `0x10` returns the timer in minutes in byte 0 (PRO X Wireless: 30), and `0x20 [minutes]` sets it. Exposed as the `power_off_timer` range control, 1–60 min.

---

## 4. Settings - `v2/settings/`

### REPORT_RATE (`0x8060`)

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getReportRateList (`0x00`) | `11 dd fi 01 ··` | none | reply byte 0 = bitmask; bit *i* ⇒ rate `(i+1)` ms supported |
| getReportRate (`0x10`) | `11 dd fi 11 ··` | none | reply byte 0 = current rate (ms) |
| setReportRate (`0x20`) | `11 dd fi 21 <ms> ··` | `[ms]` | requires host mode (see ONBOARD_PROFILES setMode) |

### EXT_REPORT_RATE (`0x8061`)

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getReportRateList (`0x10`) | `11 dd fi 11 ··` | none | reply BE-u16 flags; bit *i* ⇒ rate-table index *i* supported |
| getReportRate (`0x20`) | `11 dd fi 21 <conn> ··` | `[connection type]` | `0` wired for a direct device, `1` gaming wireless for a receiver child; reply byte 0 = current rate index |
| setReportRate (`0x30`) | `11 dd fi 31 <idx> ··` | `[rate_idx]` | requires host mode |

A function `0x00` report with software ID 0 announces a rate change on the device; the plugin re-reads getReportRate and publishes the selection through `read_status`.

**Report-rate bitmaps.** REPORT_RATE units are **milliseconds** (bit *i* ⇒ `(i+1)` ms). EXT_REPORT_RATE units are **table indices**: the 7-entry `EXT_REPORT_RATES` table maps each index to a `(label, ms)` (8/4/2/1 ms, then 500/250/125 µs which all store ms = 0). `read_report_rates` normalises both into a `Vec<ReportRateOption { wire_index, ms, label }>` so the device matches the current selection by `wire_index`, never re-deriving sub-ms rates from ms.

**Host-mode dance.** A rate change is only honoured in host mode, so `ChoiceCapability::set_choice` brackets it: read mode → if onboard, `set_onboard_mode(host=true)` → `set_report_rate(wire_index, ext)` → `set_onboard_mode(host=false)` → re-enable SW RGB control (the firmware reclaims the LEDs on the onboard transition). Already-host devices skip the bracketing.

### ADJUSTABLE_DPI (`0x2201`)

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getSensorDpiList (`0x10`) | `11 dd fi 11 00 ··` | `[sensor=0]` | one request; reply byte 0 = sensor echo, then up to seven BE-u16 entries |
| getSensorDpi (`0x20`) | `11 dd fi 21 ··` | none | reply carries current DPI (BE), with/without sensor echo |
| setSensorDpi (`0x30`) | `11 dd fi 31 00 <dpi_hi> <dpi_lo> ··` | `[sensor=0, dpi_hi, dpi_lo]` (`encode_set_dpi`) | 3-byte form; a 5-byte variant is rejected by G502 X Plus (`INVALID_ARGUMENT`) |

**DPI byte order** depends on where the value lives: on the wire (`encode_set_dpi`) it is **big-endian** (`1600 = 0x0640 → 06 40`); in a profile flash sector it is **little-endian** (`40 06`). A zero current DPI uses the default DPI in reply bytes 3–4 (zero-based), as in Solaar.

**DPI list** (`dpi_list`). `getSensorDpiList` returns BE-u16 entries ending at `0x0000`, or at the end of the reply when seven entries fill it. A u16 whose top 3 bits are all set (`value >> 13 == 0b111`) is a **range marker**: low 13 bits = step, the *next* u16 = the range end; the range expands from the previous value adding `step` while below the end, and the end itself is always included even off the step grid. E.g. `400`, marker `0xE064` (step 100), end `0x0672` → 500 … 1600, then 1650. The list is sorted and deduplicated. A reply that echoes another sensor, a marker with step 0 or without a previous value, or an end below its start yields no list, and the device gets no DPI control.

### EXTENDED_ADJUSTABLE_DPI (`0x2202`) - `lib/hidpp2/pointer.lua`

Drives the `dpi` capability when ADJUSTABLE_DPI is absent. Every request addresses sensor 0, and every reply echoes the sensor in byte 0; a reply for another sensor fails the read.

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getSensorCount (`0x00`) | `11 dd fi 01 ··` | none | reply byte 0 = sensor count; `0` publishes no DPI |
| getSensorCapabilities (`0x10`) | `11 dd fi 11 00 ··` | `[sensor]` | reply `[sensor, level count, caps]`; caps bit 0 = separate Y axis, bit 1 = lift-off distance |
| getSensorDpiRanges (`0x20`) | `11 dd fi 21 00 00 <page> ··` | `[sensor, direction 0 = X, page]` | reply `[sensor, direction, page]` then 13 bytes of the list; pages 0–15 are read until the list ends |
| getSensorDpiParameters (`0x50`) | `11 dd fi 51 00 ··` | `[sensor]` | reply `[sensor, X_be, default X_be, Y_be, default Y_be, lift-off]` |
| setSensorDpiParameters (`0x60`) | `11 dd fi 61 00 <X_be> <Y_be> <lod> ··` | `[sensor, X, Y, lift-off]` | reply echoes the sensor |

The pages join into one byte stream of BE-u16 words ending at `0x0000`; a word may span two pages. A word of `0xE000` or more is a range marker whose low 13 bits are the step: the values run from the previous word, by the step, to the next word, which is always included. A marker with step 0, without a previous word or with an end below its start yields no list. The X list is the `dpi` capability's list, and the current DPI is the X parameter.

The write has no "leave unchanged" value, so it reads the parameters first: Y is the new DPI when the sensor has a separate Y axis and `0` otherwise, and the lift-off distance is written back as read when the sensor has one and `0` otherwise. The parameters are read back after the write; a DPI the sensor did not take is written once more, and a sensor that still reports another DPI fails the write. A function `0x00` report with software ID 0 announces new parameters; the plugin re-reads them and publishes the X DPI.

### ONBOARD_PROFILES (`0x8100`)

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getInfo (`0x00`) | `11 dd fi 01 ··` | none | `info[4]` = ROM profile count, `info[7:9]` = sector size (BE), `parse_onboard_caps` |
| setMode (`0x10`) | `11 dd fi 11 <mode> ··` | `[0x02]`=host, `[0x01]`=onboard | |
| getMode (`0x20`) | `11 dd fi 21 ··` | none | reply byte 0: `0x02`=host, `0x01`=onboard |
| setCurrentProfile (`0x30`) | `11 dd fi 31 00 <slot> 00 ··` | `[0x00, slot, 0x00]` | |
| getCurrentProfile (`0x40`) | `11 dd fi 41 ··` | none | reply bytes 0..2 = active sector (BE); `0xFFFF`/`0x0000` = none (host) → `None` |
| memoryRead (`0x50`) | `11 dd fi 51 <sec_hi sec_lo off_hi off_lo> ··` | sector + offset (BE u16) | reply = 16-byte chunk |
| memoryAddrWrite / erase (`0x60`) | `11 dd fi 61 <sec_hi sec_lo> 00 00 <sz_hi sz_lo> ··` | `[sector, 0,0, size]` | addresses the writable RAM sector |
| memoryWrite (`0x70`) | `11 dd fi 71 <16 data bytes>` | 16-byte chunk | repeated per slice |
| memoryWriteEnd / commit (`0x80`) | `11 dd fi 81 ··` | none | commits the staged sector |

**Mode byte:** `0x01` = onboard (firmware drives DPI/LEDs/buttons), `0x02` = host (host software drives them). Host mode is required for report-rate changes and per-control divert.

**Sector read/write** (`Hidpp20::read_profile_sector` / `write_profile_sector`). A read loops memoryRead at 16-byte offsets with a final tail read clamped to the sector size. A write must target a **writable RAM sector** (`0x000N`), never a read-only `0x01xx` ROM address: erase (0x60) → write 16-byte chunks (0x70) → commit (0x80). The sector's trailing 2 bytes must be a valid CRC16 (see [protocol.md](protocol.md)) or the device silently discards the write.

**Profile-sector layout** (255 bytes on the G502 X Plus):

| Byte(s) | Field | Meaning |
|---------|-------|---------|
| 0 | report rate | ms (`01` = 1 ms) |
| 1 | resolution default index | active DPI step; clamped to `step_count − 1` on write |
| 2 | resolution shift index | DPI-shift step; reset to 0 when out of range |
| 3..13 | DPI steps | 5 × u16 **little-endian** (`0x0000`/`0xFFFF` = unused) |
| 13..28 | DPI colours | 5 × RGB |
| 28..30 / 30..32 | power-save / power-off timeout | u16 LE seconds (`60` / `300`) |
| 32..96 | button bindings | 16 × 4 bytes, physical button order (see below) |
| 96..160 | shifted bindings | same format, G-shift layer |
| 160..208 | name | UTF-16; `FF` = unnamed |
| 208..252 | LED effects | 4 × 11 bytes `[effect id, p0..p9]` (active zone 0/1, inactive zone 0/1); ids/params as RGB_EFFECTS |
| (size−2)..size | CRC16 | big-endian, over `bytes[0 .. size−2]`; matches getCRC (`0xA0`) |

Everything outside the DPI bytes is preserved verbatim on a DPI patch.

**Button binding** (4 bytes):

| Bytes | Meaning |
|-------|---------|
| `80 01 hi lo` | HID mouse button bitmask (`00 01` left … `00 10` button 5) |
| `80 02 mod key` | HID keyboard key |
| `80 03 hi lo` | HID consumer usage |
| `90 nn 00 00` | special: `01` wheel left, `02` wheel right, `03` DPI up, `04` DPI down, `07` DPI shift, `0A` profile cycle (G502 X Plus defaults) |
| `00 page 00 offset` | onboard macro at sector page / offset |
| `FF FF FF FF` | disabled / unbound |

G502 X Plus defaults in physical order: left, right, middle, back, DPI shift (thumb), forward, wheel left, wheel right, G9 profile cycle, G8 DPI up, G7 DPI down.

**Default button actions.** A MOUSE_BUTTON_SPY mouse takes its default remap actions from the active profile's base bindings: binding *i* belongs to physical button *i + 1* (cid `(i XOR 8) + 1`). Special `03` becomes DPI cycle up, `04` DPI cycle down, and `07` a momentary DPI of the profile's shift stage (`dpi[dpi_shift]`); every other binding, profile cycle included, has no host default. A model profile with its own `defaults` list replaces them.

**Codec** (`lib/hidpp2/profile.lua`): `parse` decodes every field above into a table (keeping the source bytes, so anything unknown survives) and `serialize` writes them back with a fresh CRC. DPI edits go through it; sectors shorter than the full layout fall back to patching only the DPI header.

**Signature effect.** LED records 1–2 (active) and 3–4 (power saving) of the G502 X Plus profile hold the firmware's own signature animation, `0x0F`/`0x10` (other pairs: `0x18`/`0x19`, `0x1A`/`0x1B`). It is not in the RGB_EFFECTS table, so it is advertised from the profile as the native effect `signature` (named "Pulsar Point" on the G502 X Plus). Applying it writes all four records (active id in 1–2, inactive id in 3–4, brightness in p7) to the active writable profile when they differ, then releases LED software control (`setSWControl [01 00 00]`) so the firmware plays the profile lighting. Any later host effect reclaims control.

### HIRES_WHEEL (`0x2121`)

Scroll-wheel resolution/direction/diversion + ratchet switch. `read_hires_wheel` reads three functions and decodes them via `parse_hires_wheel` into a `HiresWheel` struct; writes go through `set_hires_wheel_mode`, a read-modify-write of the mode byte.

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getCapability (`0x00`) | `11 dd fi 01 ··` | none | reply byte 0 = ratchet multiplier; byte 1 flags: `0x08` = has-invert, `0x04` = has-ratchet |
| getMode (`0x10`) | `11 dd fi 11 ··` | none | reply byte 0 mode bits: `0x04` = invert, `0x02` = hi-res, `0x01` = HID++ target (diversion) |
| setMode (`0x20`) | `11 dd fi 21 <mode> 00 ··` | `[mode, 0]` | RMW: read byte 0, clear `mask`, OR in `value & mask`, write back |
| getRatchet (`0x30`) | `11 dd fi 31 ··` | none | reply byte 0 bit `0x01` = ratchet engaged |

Feature presence over-declares: a keyboard may advertise `0x2121` with no physical wheel. `read_hires_wheel` requires all three reads to succeed with ≥2 bytes, so a device that errors on getRatchet decodes to `None` and exposes no wheel controls.

### Fn inversion (`0x40A3`, `0x40A2`, `0x40A0`) - `lib/hidpp2/keyboard.lua`

F-row inversion (media keys vs F1–F12), the boolean `fn_inversion`. Inversion on means a bare F-key does the media function. The first present of `0x40A3`, `0x40A2` and `0x40A0` is used. The state is re-read on every `get_booleans`.

| Feature | Function | Bytes sent | Params | Notes |
|---------|----------|-----------|--------|-------|
| FN_INVERSION_MULTI_HOST (`0x40A3`) | getGlobalFnInversion (`0x00`) | `11 dd fi 01 FF ··` | `[host]` | reply `[host, inverted, default, caps]`; byte 1 ≠ 0 = inverted |
| `0x40A3` | setGlobalFnInversion (`0x10`) | `11 dd fi 11 <host> <0/1> ··` | `[host, state]` | reply echoes `[host, state, default, caps]` |
| FN_INVERSION_WITH_DEFAULT_STATE (`0x40A2`) | getGlobalFnInversion (`0x00`) | `11 dd fi 01 ··` | none | reply `[state, default]` |
| `0x40A2` | setGlobalFnInversion (`0x10`) | `11 dd fi 11 <0/1> ··` | `[state]` | reply `[state, default]` |
| FN_INVERSION (`0x40A0`) | getGlobalFnInversion (`0x00`) | `11 dd fi 01 ··` | none | reply byte 0, low nibble = state |
| `0x40A0` | setGlobalFnInversion (`0x10`) | `11 dd fi 11 <0/1> ··` | `[state]` | reply carries no state; the plugin reads it back with `0x00` |

`0x40A3` reads address `0xFF`. A `0x40A3` write addresses the current host slot read from HOSTS_INFO (`0x1815`) function `0x00`, reply byte 3; only a keyboard without HOSTS_INFO is written at `0xFF`. A state byte other than `0`/`1` on `0x40A2`/`0x40A0` is logged once. A write whose echoed or read-back state differs from the requested one fails.

Broadcasts: on `0x40A3` any long report with software ID 0 (Fn+Esc on the keyboard, or another host), on `0x40A2` an unsolicited function `0x10` report. The plugin re-reads the state and never writes. `0x40A0` announces nothing.

### HOSTS_INFO (`0x1815`) and CHANGE_HOST (`0x1814`) - `lib/hidpp2/hosts.lua`

| Feature | Function | Bytes sent | Params | Notes |
|---------|----------|-----------|--------|-------|
| HOSTS_INFO | getFeatureInfo (`0x00`) | `11 dd fi 01 ··` | none | reply byte 0 capabilities (bit 0 = names readable), byte 2 host count, byte 3 current host (0-based) |
| HOSTS_INFO | getHostInfo (`0x10`) | `11 dd fi 11 <host> ··` | `[host]` | reply `[host, status, bus, pages, name length, name capacity]`; status `0` empty, `1` paired; bus `1` eQuad, `2` USB, `3` Bluetooth, `4` BLE, `5` BLE Pro |
| HOSTS_INFO | getHostFriendlyName (`0x30`) | `11 dd fi 31 <host> <offset> ··` | `[host, byte offset]` | reply `[host, offset, 14 name bytes]` |
| CHANGE_HOST | getHostInfo (`0x00`) | `11 dd fi 01 ··` | none | reply `[host count, current host, capabilities]` |
| CHANGE_HOST | setCurrentHost (`0x10`) | `11 dd fi 11 <host> ··` | `[host]` | no reply: the device leaves for that host |

**Easy-Switch.** A device with CHANGE_HOST gets the choice `easy_switch_host`, one option per host. With HOSTS_INFO each option names the computer paired to it: the name is read in 14-byte chunks by byte offset up to the reported name length, and cut at the first zero byte; a reply for another host or offset, or a refused read, leaves the option unnamed. A slot is empty only when its status is `0` and its name length is `0` (some devices report every slot with status `0`); an empty slot is labelled so and cannot be selected. Selecting a host beyond the count or an empty slot fails without a write; selecting the current host sends nothing. Otherwise setCurrentHost is sent without waiting for a reply, since the device leaves the link, and the new host is published as selected.

### BRIGHTNESS_CONTROL (`0x8040`)

Keyboard backlight level + optional on/off. `parse_brightness_info` decodes getInfo into a `BrightnessInfo { min, max, has_on_off, steps }`.

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getInfo (`0x00`) | `11 dd fi 01 ··` | none | reply: `[max_be, steps_and_flags, caps, min_be]`; `steps = steps_and_flags & 0x0F`, `has_on_off = caps & 0x04` |
| getBrightness (`0x10`) | `11 dd fi 11 ··` | none | reply bytes 0–1 = level (BE u16) |
| setBrightness (`0x20`) | `11 dd fi 21 <level_be> ··` | level BE u16 | clamped to `[min, max]` before the write |
| getOnOff (`0x30`) | `11 dd fi 31 ··` | none | reply byte 0 bit `0x01` = on (only meaningful when `has_on_off`) |
| setOnOff (`0x40`) | `11 dd fi 41 <0/1> ··` | `[0/1]` | on/off toggle |

### Setting modules - `lib/hidpp2/`

The settings below are controls of the `controls` capability. Each is probed only when its feature is in the device's table; a probe the device refuses leaves that setting out and keeps the others. Multi-byte values are big-endian unless noted.

Every write is read back, from a getter or from a reply in the getter's layout. A read-back that still carries the old value fails the write; a different value (firmware rounding) is published as read. Ranges and choices reach the host through `read_status` from the plugin's cache, which writes and broadcasts refresh; booleans reach it through `get_booleans`, which re-reads the SmartShift mode, the performance mode and the Fn inversion and returns the other booleans from the cache. Broadcast handling follows [protocol.md](protocol.md): the event path only reads.

#### SMARTSHIFT_ENHANCED (`0x2111`) / SMARTSHIFT (`0x2110`) - `lib/hidpp2/wheel.lua`

`0x2111` is used when present.

| Feature | Function | Bytes sent | Params | Notes |
|---------|----------|-----------|--------|-------|
| `0x2111` | getCapabilities (`0x00`) | `11 dd fi 01 ··` | none | reply `[caps, default auto-disengage, default torque, max force]`; caps bit 0 = tunable torque |
| `0x2111` | getRatchetControlMode (`0x10`) | `11 dd fi 11 ··` | none | reply `[mode, auto-disengage, torque %]` |
| `0x2111` | setRatchetControlMode (`0x20`) | `11 dd fi 21 <mode> <auto> <torque> ··` | `0` = unchanged | reply as getRatchetControlMode |
| `0x2110` | getRatchetControlMode (`0x00`) | `11 dd fi 01 ··` | none | reply `[mode, auto-disengage, default auto-disengage]` |
| `0x2110` | setRatchetControlMode (`0x10`) | `11 dd fi 11 <mode> <auto> 00 ··` | `0` = unchanged | reply as getRatchetControlMode |

Mode `1` is free spin, `2` ratchet; another mode is logged once. Auto-disengage `1`–`0xFE` is the wheel speed in quarter turns per second at which the ratchet lets go; `0xFF` keeps the ratchet. Controls: boolean `smartshift_ratchet` (re-read on every `get_booleans`, since the wheel button changes it), range `smartshift_threshold` 1–255, and range `smartshift_torque` 1–100 only with the tunable-torque bit. A write sends only the changed field and checks the reply.

The values are volatile: the device forgets them when it powers down. The plugin remembers each field it wrote, per unit ID (or product and device number), and follows later wheel-button changes of a remembered mode; when the device initializes again with other values, it writes the remembered ones back.

#### THUMBWHEEL (`0x2150`) - `lib/hidpp2/wheel.lua`

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getThumbwheelInfo (`0x00`) | `11 dd fi 01 ··` | none | reply `[native_be, diverted_be, direction, caps]`: bytes 0–1 native resolution, 2–3 diverted resolution, byte 4 bit 0 = positive rotation is right/front, byte 5 bit 3 = single tap |
| getThumbwheelStatus (`0x10`) | `11 dd fi 11 ··` | none | reply `[mode, flags]`; mode `0` native HID, `1` diverted to HID++; flags bit 0 = direction inverted |
| setThumbwheelReporting (`0x20`) | `11 dd fi 21 <mode> <invert> 00 ··` | `[mode, invert]` | ack; the status is read back |
| event (`0x00`, software ID 0) | | | `[rotation_be (signed), time_be, status, flags]`; status `0` inactive, `1` start, `2` active, `3` stop; flags bit 3 = single tap |

Booleans `thumbwheel_invert` and `thumbwheel_diversion`. While diverted, rotation arrives as events and becomes the synthetic buttons *Thumb Wheel Left* (`0xf001`) and *Thumb Wheel Right* (`0xf002`), plus *Thumb Wheel Tap* (`0xf003`) with the single-tap capability (see [synthetic buttons](#synthetic-buttons)). Rotation is scaled by native ÷ diverted resolution; every whole native unit is one click, and the remainder carries until the next `start` report. A tap counts only in an `inactive` report: a tap bit during a roll is the finger that rolled the wheel. A resolution of `0` is logged once and taken as 1:1. Closing the device hands a diverted wheel back to native reporting. The event path writes nothing. Unverified on hardware.

#### GESTURE_2 (`0x6501`) thumb wheel - `lib/hidpp2/gestures.lua`

Older MX mice without THUMBWHEEL report their thumb wheel as gesture 46 of this feature. A device with `0x2150` never uses it.

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getGestureDescriptors (`0x00`) | `11 dd fi 01 <index_be> 00 ··` | `[field index]` | reply: eight 2-byte fields `[flags, id]` from that index; flags `0x01` ends the table, bit 7 marks a gesture, bit 1 a divertable one |
| getDiverted (`0x30`) | `11 dd fi 31 <offset> 01 <mask> ··` | `[byte offset, count, mask]` | reply byte 0 & mask = diverted |
| setDiverted (`0x40`) | `11 dd fi 41 <offset> 01 <mask> <value> ··` | `[byte offset, count, mask, value]` | read back with `0x30` |
| event (`0x00`, software ID 0) | | | a step report is `23 00 03 <step>`, the step a signed byte, positive = right; `11 …` and `31 …` mark the start and end of a roll |

The table is read eight fields a page, at most 1024 fields. Gesture 46's diversion index counts the divertable gestures before it; the bit is `1 << (index & 7)` at byte offset `index >> 3`. A gesture 46 that is not divertable is left out. Boolean `thumbwheel_diversion`; while diverted, each step is one click of *Thumb Wheel Left* or *Thumb Wheel Right*. Closing the device releases the diversion. The other gestures of the table carry no documented event layout and are not offered. Unverified on hardware.

#### LED_CONTROL (`0x1300`) - `lib/hidpp2/leds.lua`

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getLedCount (`0x00`) | `11 dd fi 01 ··` | none | reply byte 0 = LED count |
| getLedInfo (`0x10`) | `11 dd fi 11 <index> ··` | `[index]` | reply `[index, kind, physical LEDs, caps_be, nv caps]`; kind `1` battery, `2` DPI, `3` profile, `4` logo, `5` status; caps bit 0 = can be off, bit 1 = can be on |
| getSwControl (`0x20`) | `11 dd fi 21 ··` | none | reply byte 0 ≠ 0 = software controls the LEDs |
| setSwControl (`0x30`) | `11 dd fi 31 <0/1> ··` | `[on]` | read back with `0x20` |
| setLedState (`0x50`) | `11 dd fi 51 <index> <state_be> ··` | `[index, state]` | state `0x0001` off, `0x0002` on |

Boolean `led_software_control`, read from the device and never set by the plugin on its own: while it is off the firmware shows its own indications (battery, DPI). One choice `led_<index>` per LED that supports a state, offering the states its capabilities name; a write while the firmware controls the LEDs is refused. There is no state getter: an LED write is confirmed by its acknowledgement and the written state is kept by the plugin, and forgotten when software control ends. A plugin that took software control hands it back on close. An unknown kind is logged once and the LED is named by its number. Unverified on hardware.

#### ILLUMINATION (`0x1990`) - `lib/hidpp2/illumination.lua`

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getIllumination (`0x00`) | `11 dd fi 01 ··` | none | reply byte 0 bit 0 = on |
| setIllumination (`0x10`) | `11 dd fi 11 <0/1> ··` | `[on]` | read back |
| getBrightnessInfo (`0x20`) | `11 dd fi 21 ··` | none | reply `[caps, min_be, max_be, resolution_be, levels]` |
| getBrightness (`0x30`) | `11 dd fi 31 ··` | none | reply BE-u16 |
| setBrightness (`0x40`) | `11 dd fi 41 <value_be> ··` | value | read back |
| getColorTemperatureInfo (`0x70`) | `11 dd fi 71 ··` | none | as getBrightnessInfo |
| getColorTemperature (`0x80`) | `11 dd fi 81 ··` | none | reply BE-u16, kelvin |
| setColorTemperature (`0x90`) | `11 dd fi 91 <value_be> ··` | value | read back |

Boolean `light`, ranges `light_brightness` and `light_temperature` with the minimum, maximum and resolution (step) the info functions report; a value is snapped to the step before the write. A control whose info reports no range is left out; a range with a maximum below its minimum is logged once. Every write re-reads the state, brightness and colour temperature. Events with software ID 0 and function `0` (state), `1` (brightness) or `2` (colour temperature), which the light's own buttons cause, re-read all three; functions `3` and `4` (effective maximum, clamping) are not light changes. Unverified on hardware.

This is the feature behind Litra Glow (`0xc900`) and Litra Beam (`0xc901`) lights on their `0xff43/0x0202` collection; the vendor-wide entry reaches them. Their legacy write-only reports (`11 ff 04 1c|4c|9c …`) are this feature at index 4, functions 1, 4 and 9. Published ranges for these lights are 20–250 lm (Glow) and 30–400 lm (Beam) and 2700–6500 K in 100 K steps; the plugin takes the ranges from the light itself.

#### SOLAR_DASHBOARD (`0x4301`) - `lib/hidpp2/solar.lua`

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| setLightMeasure (`0x00`) | `11 dd fi 01 <reports> <period> ··` | `[report count, period s]` | the plugin asks for one report, `[1, 1]` |
| setLed (`0x10`) | `11 dd fi 11 <colour> ··` | `[colour]` | `0` off, `1` red, `2` orange, `3` green |
| events (`0x00` battery, `0x10` light measure, `0x20` light-check button), software ID 0 | | | `[battery %, lux_be]` |

The feature has no getters: the battery level and the light level arrive only in events. The plugin asks for one report at initialization, and the action `solar_measure` asks again. Each event updates the battery capability (charging above 200 lux, discharging otherwise, as Solaar does for the K750) and the read-only range `solar_light_level`; a level above 100 is logged once and ignored. The choice `solar_led` is confirmed by its acknowledgement and kept by the plugin. The event path writes nothing. Unverified on hardware.

#### CROWN (`0x4600`) - `lib/hidpp2/wheel.lua`

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getInfo (`0x00`) | `11 dd fi 01 ··` | none | reply byte 0 control capabilities; bit 2 = mechanised ratchet |
| getMode (`0x10`) | `11 dd fi 11 ··` | none | reply `[reporting, ratchet, rotation timeout, short/long timeout, double-tap speed]`; ratchet `1` free, `2` ratchet |
| setMode (`0x20`) | `11 dd fi 21 00 <ratchet> 00 00 00 ··` | same five bytes, `0` = unchanged | ack; the mode is read back |

Boolean `crown_ratchet`, only with the mechanised-ratchet bit. Unverified on hardware.

#### VERTICAL_SCROLLING (`0x2100`) / MOUSE_POINTER (`0x2200`) - `lib/hidpp2/pointer.lua`

| Feature | Function | Bytes sent | Notes |
|---------|----------|-----------|-------|
| `0x2100` | getRollerInfo (`0x00`) | `11 dd fi 01 ··` | reply `[roller type, ratchets per turn, lines per notch]`; types `1` standard, `3` 3G, `4` micro-ratchet, `5` touchpad, `6` touchpad with natural scrolling; lines `0` = system default, `0xFF` = one page |
| `0x2200` | getMousePointerInfo (`0x00`) | `11 dd fi 01 ··` | reply `[resolution_be, flags]`; flags bits 0–1 = acceleration (none, low, medium, high) |

Read-only ranges `wheel_ratchets`, `wheel_lines`, `sensor_resolution` and `pointer_acceleration`. An unknown roller type is logged once.

#### POINTER_MOTION_SCALING (`0x2205`) - `lib/hidpp2/pointer.lua`

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getPointerScaling (`0x00`) | `11 dd fi 01 ··` | none | reply BE 8.8 fixed point; `0x0100` = 1× |
| setPointerScaling (`0x10`) | `11 dd fi 11 <hi> <lo> 00 ··` | factor | the factor is read back with `0x00` |

Range `pointer_speed` in percent, 13–300 (`0x0020`–`0x0300`). The plugin clamps the factor itself: some firmware stores any non-zero value. A stored factor outside the range is published at the nearest end.

#### MODE_STATUS (`0x8090`) - `lib/hidpp2/pointer.lua`

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getModeStatus (`0x00`) | `11 dd fi 01 ··` | none | reply byte 0 bit 0 = performance mode |
| setModeStatus (`0x10`) | `11 dd fi 11 <status0> 00 01 00 ··` | `[status 0, status 1, mask 0, mask 1]` | only the masked performance bit changes; the state is read back |
| getDeviceConfig (`0x20`) | `11 dd fi 21 ··` | none | reply BE-u16 capabilities; bit 0 = hardware switch, bit 1 = software switch |

Boolean `performance_mode`, read-only without the software-switch bit (byte 1 bit 1). Unverified on hardware.

#### BACKLIGHT2 (`0x1982`) - `lib/hidpp2/keyboard.lua`

All multi-byte fields are little-endian.

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getBacklightConfig (`0x00`) | `11 dd fi 01 ··` | none | reply `[enabled, options_le, effects_le, level, hands-out_le, hands-in_le, powered_le, not-powered_le]` |
| setBacklightConfig (`0x10`) | `11 dd fi 11 <enabled> <options> FF <level> <4 × duration_le> ··` | 12 bytes | `0xFF` keeps the effect; persists |
| getBacklightInfo (`0x20`) | `11 dd fi 21 ··` | none | reply `[level count, level, status, effect, …]`; status `0`–`5` (disabled, critical battery, automatic, automatic saturated, temporary manual, permanent manual) |

Options: bits 0–2 enabled options (bit 2 power saving), bits 3–4 the mode (`1` automatic, `2` temporary manual, `3` permanent manual), bit 10 power saving supported, bit 11 automatic supported, bit 13 permanent manual supported. Durations are in 5-second units, up to `0x05A0`.

A write re-reads the config and sends it back whole with one change, keeping option bits 5–7, the effect, the plugged-in and fourth durations. Temporary manual mode cannot be written and is sent as automatic. Controls: boolean `backlight`; boolean `backlight_auto` with permanent manual and automatic support (turning it off holds the level the keyboard shows); range `backlight_level` 0 to count−1 with permanent manual support, version 3 or later and more than one level (a level write selects permanent manual mode); boolean `backlight_power_save` with its support bit; range `backlight_timeout` in seconds, 5–7200, from version 3, setting both inactivity fades. The config and info are read back after a write. A function `0x00` report with software ID 0 announces a change (backlight keys, light sensor, battery) and both are re-read. A status above `5` is logged once.

#### DISABLE_KEYS (`0x4521`) - `lib/hidpp2/keyboard.lua`

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getCapabilities (`0x00`) | `11 dd fi 01 ··` | none | reply byte 0 = keys that can be disabled |
| getDisabledKeys (`0x10`) | `11 dd fi 11 ··` | none | reply byte 0 = disabled keys |
| setDisabledKeys (`0x20`) | `11 dd fi 21 <mask> ··` | `[mask]` | replaces the whole set; read back with `0x10` |

Bits: 0 Caps Lock, 1 Num Lock, 2 Scroll Lock, 3 Insert, 4 Windows. One boolean per capable key: `disable_caps_lock`, `disable_num_lock`, `disable_scroll_lock`, `disable_insert`, `disable_windows_key`. An unsolicited function `0x20` report announces a new set.

#### MULTI_PLATFORM (`0x4531`) / DUAL_PLATFORM (`0x4530`) - `lib/hidpp2/keyboard.lua`

`0x4531` is used when present. Both are the choice `platform`, the key layout the keyboard sends.

| Feature | Function | Bytes sent | Params | Notes |
|---------|----------|-----------|--------|-------|
| `0x4531` | getFeatureInfos (`0x00`) | `11 dd fi 01 ··` | none | reply `[caps_be, platform count, descriptor count, host count, current host, current platform]`; caps `0x0200` = software can set the platform; platform `0xFF` = none |
| `0x4531` | getPlatformDescriptor (`0x10`) | `11 dd fi 11 <descriptor> ··` | `[descriptor]` | reply `[platform, descriptor, OS mask_be, from version, from revision, to version, to revision]` |
| `0x4531` | getHostPlatform (`0x20`) | `11 dd fi 21 <host> ··` | `[host]` | reply `[host, status, platform, source, auto platform, auto descriptor]` |
| `0x4531` | setHostPlatform (`0x30`) | `11 dd fi 31 <host> <platform> ··` | `[host, platform]` | read back with `0x20` |
| `0x4530` | getPlatform (`0x00`) | `11 dd fi 01 ··` | none | reply byte 0: `0` iOS/macOS, `1` Android/Windows |
| `0x4530` | setPlatform (`0x20`) | `11 dd fi 21 <platform> ··` | `[platform]` | read back with `0x00` |

OS mask bits: `0x0100` Windows, `0x0200` Windows Embedded, `0x0400` Linux, `0x0800` ChromeOS, `0x1000` Android, `0x2000` macOS, `0x4000` iOS, `0x8000` webOS, `0x0001` Tizen. Each `0x4531` option lists the operating systems of all descriptors of its platform. A `0x4531` platform is set for the current host, and only with the set capability and a current host below the host count. Any unsolicited `0x4531` report, and a function `0x00` report on `0x4530`, announce a change. `0x4530`'s set function is not settled across implementations (some use `0x10`); `0x20` either takes the write or is refused, and the read-back decides. Unverified on hardware.

#### LOCK_KEY_STATE (`0x4220`) - `lib/hidpp2/keyboard.lua`

getLockState (`0x00`, `11 dd fi 01 ··`) answers byte 0: bit 0 Num Lock, bit 1 Caps Lock, bit 2 Scroll Lock. Read-only booleans `num_lock`, `caps_lock`, `scroll_lock`. Any unsolicited report announces a change. Other bits are logged once. Unverified on hardware.

#### HAPTIC_FEEDBACK (`0x19B0`) - `lib/hidpp2/haptics.lua`

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getHapticConfig (`0x10`) | `11 dd fi 11 ··` | none | reply `[flags, intensity %, levels]`; flags bit 0 = enabled, bit 1 = power saving |
| setHapticConfig (`0x20`) | `11 dd fi 21 <flags> <intensity> 00 ··` | `[flags, intensity]` | reply in the getter's layout, the device's state after the write |

Boolean `haptics` and range `haptic_intensity` 0–100. A write sends the whole flags byte with only the enable bit changed. An intensity above 100 is logged once.

#### FORCE_SENSING_BUTTON (`0x19C0`) - `lib/hidpp2/haptics.lua`

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getButtonCount (`0x00`) | `11 dd fi 01 ··` | none | reply byte 0 = buttons |
| getButtonInfo (`0x10`) | `11 dd fi 11 <button> ··` | `[button]` | reply `[caps_be, default_be, max_be, min_be]`; caps bit 0 = threshold changeable |
| getButtonConfig (`0x20`) | `11 dd fi 21 <button> ··` | `[button]` | reply BE-u16 activation threshold |
| setButtonConfig (`0x30`) | `11 dd fi 31 <button> <hi> <lo> ··` | `[button, threshold]` | read back with `0x20` |

One range `force_threshold_<button>` per button with the button's own min and max, in raw device units, read-only without the changeable bit. A button whose default lies outside its range is left out and logged.

---

## 5. RGB - `v2/rgb/`

### Long-only devices

LIGHTSPEED headsets and the G560 speaker expose a vendor collection (usage page `0xFF43`, usage `0x0202`) with no short report. Every request there, ROOT included, is sent as a long report. The plugin keeps no list of such devices: the opened collection decides, and a short write the host refuses switches any other node to long reports (see [protocol.md](protocol.md)).

### BASS_TONE (`0x8305`)

`0x00` getBassToneLevel returns `[level]` (0–100), and `0x10 [level]` sets it. Exposed as the range control `bass_tone`, labelled "Bass"; the G560's model profile labels it "Subwoofer Volume".

### G560 speaker

Feature table: `0x0003`, `0x0005`, `0x8070` (4 zones), `0x8010` (G1), `0x8310` (10 bands, −20…+6 dB), `0x8320`, `0x8040` (brightness 0–100), `0x8305`. Each zone reports `00` Off, `01` Static, `03` Color Cycle, `07` (unidentified), `0A` Breathing. Native effects use COLOR_LED_EFFECTS `setZoneEffect` (`0x30`) with the same parameter layouts as RGB_EFFECTS. Its model profile adds the zone names (Left/Right Secondary, Left/Right Primary), the bass control's label and the brightness levels the firmware accepts (0, 25, 50, 100: getInfo reports four steps but not their values). The jack detection feature (`0x8320`) isn't used.

### RGB_EFFECTS (`0x8071`)

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getInfo / global (`0x00`) | `11 dd fi 01 FF FF 00 ··` | `[0xFF,0xFF,0x00]` | reply byte 2 = zone count |
| getInfo / zone (`0x00`) | `11 dd fi 01 <z> FF 00 ··` | `[zone,0xFF,0x00]` | reply byte 4 = effect count |
| getInfo / effect (`0x00`) | `11 dd fi 01 <z> <slot> 00 ··` | `[zone,slot,0x00]` | reply bytes 2..4 = firmware effect id (BE) |
| setEffect (`0x10`) | `11 dd fi 11 <zone> <slot> <p0..p9> <persist> 00 00` | 15-byte block | persist `0x01` = apply only, `0x02` = also store |
| setSWControl (`0x50`) | `11 dd fi 51 01 01 ··` | | claim host LED control |

`rgb_static_slots` scans every zone's slots and records the static slot plus a `firmware id → slot` map (`dev.lighting.effect_slots`). A slot is a position in that zone's table, so the same effect sits at different slots on different devices; effects are always addressed by firmware id, never by a fixed slot.

**Static** writes `<zone> <static slot> R G B 64 0B B8 64 00 00 00 01 00 00`.

**Zone names** come from the zone's location (getInfo / zone reply bytes 2–3, BE), with the COLOR_LED_EFFECTS location names below; a zone with no known location is "Zone *n*", and a location outside the list is logged once.

**Native effects** are derived from the firmware table, not from a per-device list. `resolve_native_effects` picks, per zone, the first variant the zone reports, and advertises an effect when any zone has one. Applying writes every such zone with persist `0x01`.

| Effect | Firmware ids (preferred first) | p0..p9 |
|--------|-------------------------------|--------|
| Off | `0x00` | zeros |
| Breathing | `0x0A` | `R G B per_hi per_lo 00 bright 00 00 00` |
| Color Cycle | `0x15` | `00 sat 00 00 00 00 per_hi per_lo bright 00` |
| | `0x03` | `00 00 00 00 00 per_hi per_lo bright 00 00` |
| Color Wave | `0x16` | `00 sat 00 00 00 00 per_hi per_lo bright dir` |
| | `0x04` | `00 00 00 00 00 00 per_lo dir bright per_hi` |
| Ripple | `0x17` | `R G B sat 00 00 per_hi per_lo 00 00` |
| | `0x0B` | `R G B 00 per_hi per_lo 00 00 00 00` |
| Decomposition | `0x0E` | `00 00 00 00 00 00 per_lo per_hi bright 00` |

`per` is milliseconds (1000–20000; Ripple 2–200), `bright` 1–100 (never 0), `sat` is the 0–100 UI value ×2.55, and `dir` is 1–8 (horizontal, vertical, center-out, inward, outward, reverse horizontal, reverse vertical, center-in). Effect tables: G502 X Plus `00 01 0A 03`; PRO X TKL `00 01 0A 15 16 17`.

### PER_KEY_LIGHTING_V2 (`0x8081`)

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getInfo / LED bitmap (`0x00`) | `11 dd fi 01 00 <page> 00 ··` | `[0x00,page,0x00]`, pages 0..2 | 3 pages × 14 bytes; zone ID = `page*112 + bit`, capped at the u8 wire limit (`parse_pk_led_bitmap_page`) |
| setIndividual (`0x10`) | `11 dd fi 11 <k r g b ×4>` | up to 4 × `(key,r,g,b)` | `encode_individual_pairs`; unused entries zero |
| setConsecutive (`0x20`) | `11 dd fi 21 <firstId> <r g b ×5>` | run start + ≤5 colours | streaming-frame run-length (`encode_frame`) |
| setRange (`0x50`) | `11 dd fi 51 00 FF r g b ··` | `[0x00,0xFF,r,g,b]` | paints whole key range |
| frameEnd / commit (`0x70`) | `11 dd fi 71 00 ··` | `[0x00]` | applies queued changes |

**Streaming frames** (`encode_frame`). A canvas frame is diffed against the last sent frame, then run-length-encoded: equal-colour spans → `setRange` (0x50), consecutive-id varying runs → `setConsecutive` (0x20), each frame ending in `frameEnd` (0x70). An unchanged frame emits no packets, so the bus write is skipped. Delta-compressed funcs 0x30/0x40 are not used.

Any strip of eight LEDs or fewer (the G502 X) uses diffed `setIndividual` batches instead. Its LEDs
fit in two reports, and explicit IDs avoid a firmware quirk where optimized
pixmap frames can leave one strip LED at its previous colour.

**Explicit per-key writes** (`encode_individual_pairs`) batch up to four `(key, r, g, b)` per `setIndividual`, padding a short final batch with its last pair (so key 0 is never zero-keyed), then `commit`.

**Per-key takes precedence over zones.** A device that advertises per-key LEDs is exposed as one per-key channel however many `0x8071` zones it reports (a keyboard with a separate logo zone reports two); the zones remain the addressing unit for native effects only.

**Discovered keyboards.** Every per-key keyboard gets its layout from the firmware; no model has a hand-written key table. Standard keys use LED id = HID keyboard usage − 3 (`A` = 1 … `Menu` = 98, modifiers 104–111; id 47 is the ISO hash key). A per-key device whose bitmap contains the letter keys is a keyboard: the full-size template when any numpad id (80–96) is advertised, TKL otherwise. Vendor ids above 111 (media keys, G-keys, logo) are laid out in ascending order in a row above the keys; usage-range ids with no standard key stay addressable but unplaced. A model profile may only add data the firmware cannot report: the physical cell of a vendor key (`extra_key_cells`), the control id behind a vendor key (`vendor_key_controls`) and `gkeys_on_function_row` where G-keys share the F-row.

### Model profiles

[`lib/hidpp2/profiles.lua`](../lib/hidpp2/profiles.lua) holds the only per-model data, matched by USB product ID or wireless ID. Every other device gets the device-derived values above, and so does a listed model for anything its profile leaves out. A profile changes labels, positions and bindings, never which capabilities a device publishes:

| Model | Profile data | Without it |
|-------|--------------|------------|
| G502 X Plus (`C095`, wpid `4099`) | button names, LED order, signature effect name, default actions | numbered buttons beyond the first four, firmware LED order, "Signature"; the same defaults from the onboard profile |
| G502 Hero (`C08B`) | button names, default actions | as above |
| PRO X TKL (`C352`, wpid `40B0`) | vendor key cells, G-keys on F1–F*n* | vendor keys in the generic row; F-keys not tied to G-key remaps |
| G915 X (`C356`, wpid `40B5`) | vendor key cells, vendor key control ids | vendor keys in the generic row; G-keys and media keys not selectable from the keyboard picture |
| G560 (`0A78`) | zone names, bass control label, brightness levels, EQ presets | location zone names, "Bass", any brightness value, the same presets from the band frequencies |

### PROFILE_MANAGEMENT (`0x8101`) - `lib/hidpp2/profile_mgmt.lua`

The file-based successor of ONBOARD_PROFILES on newer keyboards (G515 family, G915 X). Logitech publishes no specification; the layout below was read from a G915 X LIGHTSPEED (every byte of its flash directories and profiles) and cross-checked with [logirgb's research](https://github.com/mevdschee/logirgb/blob/main/research/8101-profile-management.md) (MIT) and Solaar's claim sequence. Nothing in it is model-specific: the plugin uses it for any device that enumerates `0x8101`.

| Function | Bytes sent | Reply | Notes |
|----------|-----------|-------|-------|
| getCapabilities (`0x00`) | none | `01 01 00 80 05 80 7f 7f 07 14 ff ff ff 20 03 07` on the G915 X | bytes 2–3 = buffer size (128), byte 14 = onboard profile count |
| getTagList (`0x10`) | `[00, offset]` | tag bytes from `offset`, `ff` ends | see **Profile tags** |
| startWrite (`0x20`) | `[len u16]` | - | opens the edit buffer |
| writeBuffer (`0x30`) | 16 data bytes | - | appends to the buffer |
| getSetMode (`0x60`) | `[flags]`: `00` read, `05` host mode, `03` onboard | `[mode, active file u16]`, mode bit 0 = onboard, bit 1 = firmware power management | every written value except `05` means onboard |
| save (`0x70`) | `[address u16, len u16, crc32 u32]` | - | commits the buffer to flash. The checksum is CRC-32 (IEEE, big-endian) of the data for a file, and the directory's own header checksum for a directory; HID++ error `0x02` otherwise |
| load (`0x80`) | `[address u16, len u16]` | - | flash to buffer; HID++ error `0x04` for a file never written |
| configure (`0x90`) | `[type u16, 01, file id u16, len u16, crc32 u32]` | - | the firmware reloads the file: `81 01 01 00 01 00 63 <crc>` activates profile 1. Length and checksum must match the directory entry (HID++ error `0x04` otherwise), so the directory is written first |
| readBuffer (`0xc0`) | `[offset u16]` | 16 buffer bytes | |

**Addresses.** The high byte is the partition (`0x00` user, `0x01` factory), the low byte a 128-byte sector. Sector 0 of each partition holds the directory; a file occupies as many consecutive sectors as its length needs. The factory partition is never written.

**Directory.** `[crc32 over the rest][count][count × entry][ff]`; entry = `[id, type u16, flags, len, crc32 of the file, sector]`. Live G915 X user directory: `b8 38 06 b2 03 | 01 8101 40 63 31dc3109 08 | 02 8101 40 63 f502350e 09 | 03 8101 40 63 006734cc 0a | ff` (three profiles in sectors 8–10; the factory copies sit in sectors 1–3 of partition `0x01`). File ids are unique across types; key presets (type `0x1b05`) get the next free id and the first free sector run.

**Profile tags.** The tag list describes the profile layout: `01 02 12 13 03 0c 0d 0e 0f 07 30 e0 1b05 e1 1b05 e2 1b05 e3 1b05 ff` on the G915 X. A tag at or above `0xe0` is a two-byte reference to another feature's file (`ff ff` = none). The four FULL_KEY_CUSTOMIZATION references are, in order, the key preset of the base layer (`e0`), of the Fn layer (`e1`), of the G-shift layer (`e2`), and the macro file (`e3`). The fixed tags give the 91-byte prefix every known profile shares:

| Offset | Size | Field | Live G915 X |
|--------|------|-------|-------------|
| 0 | 1 | profile id | `01`–`03` |
| 1 | 1 | version | `01` |
| 2 | 2 | idle timeout, s, BE | 60 |
| 4 | 2 | sleep timeout, s, BE | 300 |
| 6 | 24 | name (UTF-16 BE) | `ff` |
| 30 | 44 | 4 × LED record `[effect id, p0..p9]` | records 0/2 = `18`/`19` (signature pair), 1/3 zero |
| 74 | 1 | lighting flags: `03` play records 0 and 2 (signature), `00` records 1 and 3 | `03` |
| 75 | 16 | game-mode disabled-controls bitmap over the CONTROL_LIST index | `… 44 00 18 08` |
| 91 | 2 × refs | feature file references: base, Fn, G-shift presets, macros | `ff ff` × 4 |

LED records use the RGB_EFFECTS parameter layouts; records 0/1 run while active, 2/3 after the idle timeout.

**What the plugin does with it.**

- *Onboard profiles*: each user directory profile is a slot; the slot is restorable when the factory partition holds the same id, and switching uses configure. Entries cannot be disabled, so that control is rejected.
- *Host mode*: RGB_EFFECTS `manageSwControl` (`0x50`) with flags `1` is accepted but the onboard lighting stays visible, so the claim is `0x8101 0x60 [05]`, then `0x8071 0x50 [01 03 06]` (own clusters and power modes, report idle and activity), then `0x8071 0x80 [01 01]` because the firmware may have left the LEDs in power save (`02`). Host mode holds between applies: the mode write is only repeated after a release or after a `0x8101` event reports a mode change, and it waits out flash activity like the other profile-management requests; every apply still renews the `0x50`/`0x80` ownership. A profile reload (a key preset or profile write) hands the LEDs to the profile, so it renews the ownership and plays the selected host state again. Devices without `0x8101` keep `[01 01]`. The claim moves the idle timeout (`0x70`, `[getOrSet, flags u16, idle u16, sleep u16]`) to the sleep timeout, writing back the flags it read; on the idle event (`0x8071` event `0x10`, byte 0 = `00`) the plugin sets power mode off (`0x80 [01 03]`), and on activity (byte 0 = `01`) it re-applies the last lighting state. Idle never rewrites `0x50`: any `0x50` write makes the firmware report activity for about four seconds. Only the re-apply relights the LEDs after the firmware's sleep timeout. The idle/active pair the firmware emits right after a claim is ignored for two seconds. The "Host mode" control writes the saved flags and idle timeout back, releases with `0x8071 0x50 [01 00 00]`, then `0x8101 0x60 [03]`; turning it back on claims first, moves the idle timeout again and replays the last live effect.
- *Onboard lighting*: while host mode is off, a static colour or native effect is stored in the active profile (records 1 and 3, flags `00`) and the profile is re-activated, so the keyboard keeps it without the daemon. A profile that already holds the requested records is neither rewritten nor reloaded. Streaming states still claim host mode.
- *Signature*: when record 0 holds a signature pair (`18`/`19`, `1a`/`1b`, `0f`/`10`) the plugin offers it as the native effect `signature` with its two colours (`color1`, `color2`, shown side by side) and brightness read from the record. Applying it writes records 0 and 2, sets flags `03` and hands the LEDs back (the effect is not in the RGB_EFFECTS table, only the firmware plays it).
- *Restore to default*: copies the factory file of the same id over the user file, updates the directory entry's length and checksum, and re-activates the profile when it is the active one.

Every write fills the buffer, reads it back, commits, then reads the flash copy back; a mismatch aborts before the directory is touched. A directory entry holds a one-byte length, so a file over 255 bytes is refused before anything is written. Profiles are only edited when the fixed part of the tag list is exactly `01 02 12 13 03 0c 0d 0e 0f 07 30`; a device with another tag list keeps its profiles as slots that can be switched and restored but not changed. A save or configure keeps the keyboard silent for longer than the usual reply window, so every `0x8101` request waits up to four seconds instead of giving up after a few empty reads.

### COLOR_LED_EFFECTS (`0x8070`)

The **older** LED effect-type system, used by devices that predate `0x8071` RGB_EFFECTS (e.g. G502 Hero). Zones are addressed by index; each zone advertises an effect table.

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getInfo (`0x00`) | `11 dd fi 01 ··` | none | reply byte 0 = zone count (≥5-byte reply); bytes 2–3 = capabilities (`parse_color_led_zone_count`) |
| getZoneInfo (`0x10`) | `11 dd fi 11 <z> ··` | `[zone]` | reply `[index, loc_hi, loc_lo, count, caps_hi, caps_lo]` → `(zone_index, location, effect_count)` (`parse_color_led_zone_info`) |
| getZoneEffectInfo (`0x20`) | `11 dd fi 21 <z> <slot> ··` | `[zone, slot]` | reply bytes 2–3 = effect_id (BE); slot with `0x0001` = static (`parse_color_led_effect_entry`) |
| setEffect (`0x30`) | `11 dd fi 31 <zone> <slot> <10 param bytes>` | `[zone, slot, params…]` | `encode_color_led_set_effect_static`: Static (ID `0x01`) writes colour at param offset 0, ramp at 3 |
| getSwControl (`0x70`) | `11 dd fi 71 ··` | none | current SW-control state |
| setSwControl (`0x80`) | `11 dd fi 81 01 ··` | `[0x01]` | claim host LED control before writing effects |

**Zone locations** (`color_led_location_name`, per Solaar `LEDZoneLocations`): `0x0001` Primary, `0x0002` Logo, `0x0003` Left Side, `0x0004` Right Side, `0x0005` Combined, `0x0006`–`0x000B` Primary 1–6; anything else → "Unknown", logged once.

**Effect table** (`LED_EFFECTS`): Disabled `0x00`, Static `0x01`, Pulse `0x02`, Cycle `0x03`, Wave `0x04`, Boot `0x08`, Demo `0x09`, Breathe `0x0A`, Ripple `0x0B`, Decomposition `0x0E`, Signature1 `0x0F`, Signature2 `0x10`. Each carries a `LedEffectLayout` mapping param names → `(offset, size)` within the 10-byte payload (ID byte stripped). Only the static path is currently encoded; the others are decode/lookup only.

### KEYBOARD_LAYOUT_2 (`0x4540`)

`Hidpp20::read_keyboard_layout` reads func `0x00`; reply byte 0 is a country code (1 → US, 13 → CH, 14 → IT).

---

## 6. Keys / remap

### REPROG_CONTROLS_V4 (`0x1b04`)

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getControlCount (`0x00`) | `11 dd fi 01 ··` | none | reply byte 0 = control count |
| getCidInfo (`0x10`) | `11 dd fi 11 <index> ··` | `[index]` | reply `[cid_hi,cid_lo,task_hi,task_lo,flags,pos,group,gmask,…]`; flags bit 5 (`0x20`) = divertable |
| setCidReporting (`0x30`) | `11 dd fi 31 <cid_hi cid_lo flags 00 …0>` | 16-byte block (`encode_set_cid_reporting`) | flags bit 0 (`0x01`) = divert, bit 1 (`0x02`) = update-valid; remap target zero (unchanged) |

**setCidReporting 16-byte block:** bytes 0–1 = CID (BE), byte 2 = flags (`0x03` enables temporary diversion, `0x02` disables it), bytes 3–15 = `0x00` (remap target zero leaves the current target unchanged). Divert only takes effect in host mode and only for controls whose getCidInfo flags have bit 5 set.

**Gestures.** A divertable control whose getCidInfo additional flags (reply byte 8) have bit 0 set reports raw XY movement while held (the gesture button of MX mice); the first such control that is not virtual (flags bit 7) is used, else the first virtual one. The boolean `gestures` turns that on:

| Function | Bytes sent | Notes |
|----------|-----------|-------|
| getCidReporting (`0x20`) | `11 dd fi 21 <cid_be> 00 ··` | reply `[cid_be, flags]`; flags bit 0 diverted, bit 4 raw XY |
| setCidReporting (`0x30`) | `11 dd fi 31 <cid_be> 33 00 …` | divert + raw XY, each with its valid bit; off sends `22` (or `23` while the control is remapped) |
| rawXY event (`0x10`, software ID 0) | | `[dx_be, dy_be]`, signed, +x right, +y down |

While gestures are on the control itself is not reported as a button. The travel of each hold is summed; once the larger axis passes 50 units and is at least twice the other, one click of *Gesture Up*, *Down*, *Left* or *Right* (`0xf011`–`0xf014`) is reported, and nothing more until release. A hold that never commits is *Gesture Tap* (`0xf015`). A remap write on that control keeps raw XY on. Closing the device turns raw XY off. The event path writes nothing. Unverified on hardware.

### Synthetic buttons

Thumb-wheel and gesture input have no control id, so the plugin adds them to the `key_remap` buttons with ids from `0xf000` up, above every device control id. The host binds them like any button; each notch or gesture is reported as a `clicked` button event (a press and release). Binding one writes nothing to the device: diversion is switched only by `thumbwheel_diversion` and `gestures`.

### PERSISTENT_REMAPPABLE_ACTION (`0x1c00`) - `lib/hidpp2/remap.lua`

The remap backend of a device without REPROG_CONTROLS_V4, GKEY, MOUSE_BUTTON_SPY or FULL_KEY_CUSTOMIZATION. Host `0xff` is the current host.

| Function | Bytes sent | Reply |
|----------|-----------|-------|
| getCount (`0x10`) | none | `[control count, host count]` |
| getCidInfo (`0x20`) | `[index, ff, 00]` | `[cid_be]` |
| getPersistentAction (`0x30`) | `[cid_be, ff]` | `[cid_be, host, action, value_be, modifiers, status]`; status bit 0 = remapped |
| setPersistentAction (`0x40`) | `[cid_be, ff, action, value_be, modifiers]` | - |
| resetPersistentAction (`0x50`) | `[cid_be, ff]` | - |

Actions: `0x00` none, `0x01` keyboard, `0x02` mouse button (value = button mask, left = bit 0), `0x05` vertical and `0x06` horizontal roller (value = signed step), `0x07` consumer control (value = usage). The firmware performs the stored action itself and reports nothing, so a mapping is stored only for disable, a mouse button, a scroll and a media key; any other action, and any shifted action, is refused without a write. A keyboard action is not stored: the host's key chord carries a platform key code, not a HID usage. Every write is read back with getPersistentAction and fails when the device keeps another action; a reset fails while the status still reads remapped. The stored action persists in the device. Unverified on hardware.

### GKEY (`0x8010`) / MOUSE_BUTTON_SPY (`0x8110`)

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| GKEY getCount (`0x00`) | `11 dd fi 01 ··` | none | reply byte 0 = G-key count (only first 16 addressable) |
| GKEY enableSoftwareControl (`0x20`) | `11 dd fi 21 <enabled> ··` | `[0/1]` | **global** toggle, enabled when any mapping exists |
| SPY getNbButtons (`0x00`) | `11 dd fi 01 ··` | none | reply byte 0 = physical button count (G502 X Plus: 11); read unless a model profile names the buttons |
| SPY startSpy (`0x10`) | `11 dd fi 11 ··` | none | sent when the first button is mapped |
| SPY stopSpy (`0x20`) | `11 dd fi 21 ··` | none | sent when the last mapping is cleared |
| SPY getRemapping (`0x30`) | `11 dd fi 31 ··` | none | 16-byte remap table, read at discovery |
| SPY setRemapping (`0x40`) | `11 dd fi 41 <16 bytes>` | remap table | |

GKEY uses a single **global** software-control toggle. MOUSE_BUTTON_SPY reports every button through the spy event once started, and its **remap table** decides what each physical button still sends natively: entry *n−1* is the HID button that physical button *n* reports, `0` reports nothing. A G502 X Plus defaults to `01 02 03 04 00 05 00 00 00 00 00` (left, right, middle, back, -, forward). A button's entry is set to `0` while its action on the current layer is non-native: base mappings always, shifted mappings only while the daemon reports the global layer shift as held (`key_remap_layer`). A button mapped only on the shift layer therefore keeps its native click on the normal layer. Clearing a mapping restores the default entry. REPROG_CONTROLS_V4 applies the same rule to its per-control divert.

Physical button *n* is bit *n−1* of the spy event's **big-endian** u16. The plugin's cids number the same bits little-endian (`cid = bit + 1`), so physical button *n* is cid `((n − 1) XOR 8) + 1`: left click = cid 9, G9 = cid 1.

The firmware reports how many buttons it has but not what they are, so the plugin lists physical buttons 1 to getNbButtons and names the four every mouse shares: Left Click, Right Click, Middle Click, Back; the rest are "Button *n*". A model profile (`buttons`) replaces the list with the model's own names and drops buttons it does not list.

### FULL_KEY_CUSTOMIZATION (`0x1b05`) / CONTROL_LIST (`0x1b10`) - `lib/hidpp2/fkc.lua`

Keyboards without REPROG_CONTROLS or GKEY (G915 X, G515) run their key assignments from **preset files** in PROFILE_MANAGEMENT flash, one per layer: the profile's three `0x1b05` references name the base, Fn and G-shift layer presets, and the layer switch itself happens in the firmware.

| Function | Bytes sent | Reply |
|----------|-----------|-------|
| `0x1b10` getCount (`0x00`) | none | `[count]` (G915 X: 128) |
| `0x1b10` getControlList (`0x10`) | `[index]` | 8 × BE-u16 control ids from `index`; the position is the key's `cidx` |
| `0x1b05` getCapabilities (`0x00`) | none | `[config ver, macro ver, config max u16, macro max u16, max triggers, sw caps]` (G915 X: `01 00 0580 0580 7f 01`) |
| `0x1b05` getSetPowerOnParams (`0x10`) | `[set, state]` | `[power-on state]` |
| `0x1b05` getToggleKeyList (`0x20`) | none | 8 key pairs that toggle customization |
| `0x1b05` getSetEnabled (`0x30`) | `[set flags, fkc state, toggle keys state]`; `00 00 00` reads | `[fkc state, toggle keys state]` (G915 X: `01 01`) |
| `0x1b05` getSetSWConfigCookie (`0x40`) | `[set, cookie]` | `[cookie]` |

**Preset file** (type `0x1b05`): `[00][group count]` then per key `[cidx][row count]` and 9-byte rows `[row index][flags][00][action bits u16][opcode u16][params u16]`, all big-endian. Row indexes count up through the file and name the key in the trigger event; flags `0x80` marks a row that runs an action on the plain key press (disabled rows carry `0x00`). Action bits: `0x8000` disable, `0x4000` press modifiers only, low byte = modifier mask. Opcodes: `0x8000` disable, `0x8001` mouse button (params = button mask), `0x8002` keystroke (action bits = modifier mask, params = HID keycode), `0x8003` consumer usage, `0x8004` with params `0002` = G-shift. The active profile's `0x1b05` references hold the preset file ids in layer order (first = base, second = Fn, third = G-shift); a preset entry no profile references any more is reused before a new id is taken. After writing a preset the plugin activates the profile and configures each changed preset file (`0x90` with type `1b05`) **last**: the firmware keeps running the old rows until the preset itself is configured, and a profile reload after that drops the preset again. Switching or restoring a profile re-applies the device's key assignments to the profile that is then active.

Base actions go to the base layer's preset and shifted actions to the G-shift layer's; a layer whose last row goes is rewritten empty. The layer-shift key is a `0x8004`/`0002` row in the base preset, so the firmware changes layer while it is held and the host's layer shift writes nothing. A disabled key, a mouse button (`0x8001`, params = button mask, left = bit 0) and a media key (`0x8003`, params = consumer usage: play `cd`, next `b5`, previous `b6`, volume `e9`/`ea`, mute `e2`) are rows the firmware runs on its own; mouse and media presses are not reported to the daemon. Every other action becomes a disabled row: the firmware swallows the key and reports it through that layer's trigger events, and the daemon runs the action. Because the daemon resolves a shifted action through its own layer state, the plugin reports the layer key as pressed ahead of any key held on the G-shift layer and as released once none is. Clearing the last mapping leaves an empty preset. Keys are labelled by control id and bound to the keyboard picture through the control id table in `lib/hidpp2/control_keys.lua`; ids with no known key keep a hexadecimal label.

| Control ids | Keys |
|-------------|------|
| `0x004c`–`0x004f`, `0x00eb`–`0x00f6` | print screen, pause, scroll lock, menu, arrows, F1–F8 |
| `0x010b`–`0x011e` | grave, tab, caps lock, modifiers, navigation block, backslash |
| `0x0122`–`0x0161` | letters, digits, escape, F9–F12, up/down, equals, enter, backspace, minus, punctuation, space |
| `0x0169`, `0x016a` | ISO hash key and the key next to left shift (ISO variant only) |
| `0x016b`–`0x017b` | numpad |
| `0x018b`–`0x018d` | alt / start |
| `0x018f`–`0x0197` | G1–G9 |

### Button-event notifications

| Source | Payload | Decoder |
|--------|---------|---------|
| REPROG_CONTROLS_V4 `divertedButtonsEvent` | up to 4 × BE-u16 pressed CIDs, zero-padded | `parse_diverted_buttons_event` |
| GKEY / MOUSE_BUTTON_SPY | 16-bit LE press bitmap; bit *N* = CID `N+1` | `parse_button_bitmap_event` |
| FULL_KEY_CUSTOMIZATION trigger events | one list/bitmap pair per layer: functions `0`/`1` base, `2`/`3` Fn, `4`/`5` G-shift; a list is 15 row indexes of that layer's preset padded with `ff`, a bitmap 128 bits (byte 0 bit 0 = row 0) of the rows currently held; function `6` reports the enabled state (bit 0 customization, bit 1 toggle keys) | `fkc.trigger_event` |

---

## 7. Audio

### SIDETONE (`0x8300`) - gaming headsets

Mic feedback into the earcups: a single unsigned byte, `0–100`.

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| get (`0x00`) | `11 dd fi 01 ··` | none | reply byte 0 = current level |
| set (`0x10`) | `11 dd fi 11 <level> ··` | `[level]` | clamped 0–100 |

### EQUALIZER (`0x8310`) - gaming headsets

A graphic equalizer of **N signed-dB bands** read from the device, plus one editable custom curve. `equalizer_read` reads the info, the band frequencies and the current levels.

**Presets.** The device stores no named presets. A device whose band frequencies are exactly 32, 64, 125, 250, 500, 1000, 2000, 4000, 8000 and 16000 Hz (the G560) is offered Flat, FPS, MOBA, Bass Boost, Cinematic and Communications; any other band set gets only the custom curve. The preset matching the current levels is selected.

| Function | Bytes sent | Params | Notes |
|----------|-----------|--------|-------|
| getInfo (`0x00`) | `11 dd fi 01 ··` | none | reply `[count, dbRange, _, dbMin, dbMax]` |
| getFrequencies (`0x10`) | `11 dd fi 11 <start> ··` | start band index (`group·7`) | reply byte 0 = echo, then per-band freq BE-u16 at offset `2·b+1` |
| getBands (`0x20`) | `11 dd fi 21 00 ··` | read-prefix `0x00` | reply has **no** echoed prefix; `count` signed `i8` dB from byte 0 |
| setBands (`0x30`) | `11 dd fi 31 02 <b0> <b1> … ··` | `0x02` then `count` signed `i8` | write-prefix `0x02` selects the custom band set |

**getInfo fix-up:** `dbMin` and `dbMax` both 0 mean "use ∓`dbRange`": `[4, 12, 0, 0, 0]` → 4 bands spanning −12..+12 dB. When either is non-zero both are taken as given: `[4, 12, 0, 0, 6]` → 0..+6 dB. **Band encoding:** the wire byte *is* the signed dB (`-12 → 0xF4`, `+6 → 0x06`), clamped to `[dbMin, dbMax]`; no bias or scale.

**Headset discovery & transport.** LIGHTSPEED headsets (PRO X `0x0ABA`, PRO X 2 `0x0AF7`, G733 `0x0AB5`/`0x0AFE`, G535 `0x0AC4`, G935 `0x0A87`, G533 `0x0A66`) enumerate as a **single composite USB device**; headset and dongle share one PID, no separate receiver. HID++ rides **interface 3** (vendor usage page `0xFF43`), addressed at device index `0xFF`, and the interface declares **no short report**, so the plugin switches the device to long-only requests (see [protocol.md](protocol.md)). On Linux one hidraw node carries both report IDs as a single handle.

---

## 8. Responses

- **getFeature** (ROOT `0x00`) - byte 0 = the feature's runtime index; `0` = absent.
- **Battery** (UNIFIED getStatus) - byte 0 = percent (zero uses the coarse level in byte 1); byte 2 status: 0 discharging, 1–4 charging, 5 and above unknown; voltage features decode BE-u16 mV plus the flags in §3.
- **DPI** (`parse_current_dpi`) - DPI big-endian; longer replies echo the sensor in byte 0 (DPI in 1..3), shorter put DPI in 0..2. A decoded `0` reads as unknown (`None`).
- **Error replies** - sub-ID `0x8F`/`0xFF`; see [protocol.md](protocol.md).
- **Firmware / device name** - resolved at enumeration; firmware-string decode is not invoked.

Profile enabling changes only the directory flag and preserves customized profile data.
DPI writes reject ROM/out-of-range sectors and skip unchanged profile bodies.
