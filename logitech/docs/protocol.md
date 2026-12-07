# HID++ protocol

Logitech's proprietary protocol layered on USB HID: this page documents the shared wire substrate (frame format, transport routing, request/response multiplexing, sector CRC) that both protocol generations ride on.

**Credits:** based on the [Solaar](https://github.com/pwr-Solaar/Solaar) project (GPL-2.0-or-later), files `base.py`, `hidpp10.py`, `hidpp20.py` by Daniel Pavel and contributors.

---

## Overview

Two distinct generations coexist over one shared wire frame:

- **[HID++ 1.0](hidpp1.md)**: register-based, read/write a 9-bit register address. Used by the Unifying/Lightspeed receiver for pairing, device lists, and connect/disconnect notifications.
- **[HID++ 2.0](hidpp2.md)**: feature-enumerated, a device exposes a table of *features* (16-bit codes) whose runtime *indices* are discovered via the ROOT feature before any call. Used by modern mice, keyboards and headsets.

The generation-specific register and feature tables live in their own pages above. [`lib/hidpp2.lua`](../lib/hidpp2.lua) holds the framing, the request path and the HID++ 2.0 features; [`lib/hidpp1.lua`](../lib/hidpp1.lua) holds the receiver register access; [`main.lua`](../main.lua) joins the two.

---

## 1. Packet layout

Two report sizes, both built by `packet`:

| Report ID | Name | Length | Param region |
| --- | --- | --- | --- |
| `0x10` | short | 7 bytes | bytes `4..7` (3 bytes) |
| `0x11` | long | 20 bytes | bytes `4..20` (16 bytes) |

Header byte layout (both generations):

```text
Byte 0: Report ID      0x10 short / 0x11 long
Byte 1: Device number  0xFF = receiver itself or wired direct; 1-6 = paired/relayed device
Byte 2: Sub-ID         1.0: register-access sub-ID (0x80/0x81/0x82/0x83)
                       2.0: feature index (from ROOT lookup)
Byte 3: Address byte   1.0: register address low byte
                       2.0: function nibble (high) | software-ID nibble (low)
Byte 4..N: params, zero-padded to frame length (a longer payload is an error)
```

**Device-number byte.** `0xFF` addresses the receiver itself for HID++ 1.0 register access. Relayed/wireless devices use `1..=6`; a directly wired device is also addressed at `0xFF` (it is its own transport root, not slot 1).

The meaning of bytes 2-3 differs per generation: see [HID++ 1.0](hidpp1.md) (sub-ID encodes direction plus register bit 9) and [HID++ 2.0](hidpp2.md) (feature index plus function|software-id).

---

## 2. Functions

The substrate exposes transport plumbing, not device commands (those live in the generation pages).

### Short/long collections

On Windows the HID++ interface splits into a short-report collection (usage 1) and a long-report collection (usage 2) on usage page `0xFF00`; on Linux one hidraw node carries both. `send` writes a long (`0x11`) frame to the companion collection when the transport has one (`has_companion`), and every other frame to the primary collection.

**Replies land on the collection matching the reply's report ID, not the request's.** A short (`0x10`) request whose reply is a long (`0x11`) report, the norm for the `0x2B5` receiver register, arrives on the long collection. `read_any` reads the merged input of both collections, and replies are matched by content, never by the collection that carried them (see the daemon's [HID transport documentation](https://github.com/TimP4w/HaloDaemon/blob/main/docs/transports/hid.md)).

### Long-only devices

The LIGHTSPEED headsets and speakers expose an interface that declares no short report. `request` sends a ROOT call short first; when the short write is refused or left unanswered, it sets `dev.long_only` and repeats the call long. From then on every request to that device, ROOT included, goes out as a long report.

### Requests and replies

`request(dev, devnum, feature_index, func, args)` builds the frame with software ID `0x0A` and sends it; `dispatch` then reads `read_any(64)` until a report arrives with the same device number, sub-ID and address byte (and, for receiver register reads of `0x2B5` and `0x0F1`, the same selector byte; a FEATURE_SET walk entry passes a predicate instead, see [HID++ 2.0](hidpp2.md)). Reads take up to 64 bytes, the widest Logitech input report, so a 64-byte report is never cut. Every other report it reads goes back to the event path with `defer_event`, so notifications that arrive during a request reach `event` afterwards. One request is in flight at a time; the Lua worker is single-threaded.

A request waits under two bounds at once:

| Budget | Elapsed time | Empty read windows | Used for |
| --- | --- | --- | --- |
| normal | 1 s | 4 in a row | every request |
| patient | 4 s | 100 in a row | PROFILE_MANAGEMENT (`0x8101`) calls, which wait out flash writes and profile reloads |

Neither bound works alone on a receiver: it relays every paired device's notifications onto the same handle, so an active sibling keeps the line busy while a waking device outlasts a short run of empty windows. A request that exhausts its budget fails as unanswered; `retry` makes up to three attempts at an unanswered or asleep request, and a late reply to an earlier attempt satisfies the repeat because it carries the same header. The feature walk repeats each FEATURE_SET entry on its own (up to four attempts, only while unanswered; an error reply is final), so one lost report costs one repeated request instead of a new walk.

---

## 3. Parameters

| Parameter | Value | Meaning |
| --- | --- | --- |
| Short report ID | `0x10` | 7-byte frame, 3 param bytes |
| Long report ID | `0x11` | 20-byte frame, 16 param bytes |
| Receiver device number | `0xFF` | Receiver itself, or a directly wired device |
| Paired device numbers | `1..=6` | Receiver pairing slots |
| Software ID | `0x0A` | Low nibble of a HID++ 2.0 address byte |
| HID++ 1.0 error sub-ID | `0x8F` | Error raised by the receiver itself |
| HID++ 2.0 error sub-ID | `0xFF` | Error raised by the device's feature |
| Request budget | 1 s / 4 empty windows | Normal requests |
| Patient budget | 4 s / 100 empty windows | PROFILE_MANAGEMENT requests |

### CRC-16/CCITT-FALSE

Shared by the HID++ 2.0 onboard-profile flash format (`crc16`):

| Parameter | Value |
| --- | --- |
| Polynomial | `0x1021` |
| Initial value | `0xFFFF` |
| Input/output reflection | none |
| Final XOR | none (`0x0000`) |
| Check (`"123456789"`) | `0x29B1` |

Used by [HID++ 2.0](hidpp2.md) ONBOARD_PROFILES sector writes (`crc16` in [`lib/hidpp2/onboard.lua`](../lib/hidpp2/onboard.lua)).

---

## 4. Responses

- **Reply matching**: `dispatch` accepts a report whose device number, sub-ID and address byte match the request. Any other report is deferred to the event path.
- **Error replies**: `[report ID, devnum, 0x8F/0xFF, sub-ID or feature index, address byte, error code, ...]`. `0x8F` is a HID++ 1.0 error from the receiver: it answers for a relayed request when the paired device is off or unknown, and for its own registers. `0xFF` is a HID++ 2.0 error from the device's feature. The two share one code space with different meanings (`0x08` is "unknown device" from the receiver, "busy" from a device), so the error message names its source. An error reply fails the request only when its sub-ID and address bytes match it; others are deferred.
- **Sleeping devices**: a receiver can answer for a sleeping slot with a zeroed record instead of an error, and can serve ROOT from its pairing cache. Before trusting a receiver child, the plugin pings it with ROOT getProtocolVersion carrying the echo byte `0x5A`; only the live device returns a non-zero protocol version with the echo. A zero FEATURE_SET index, or a feature walk that finds no feature, also means the device is asleep. A sleeping device fails `initialize` with `{ ok = false }`.

---

## 5. Polling & notifications

Reports that no request claims reach `event_source`, which routes them before `event` runs:

- **`0x41` and `0x4A`** (receiver connection and pairing-lock notifications) go to the receiver root, whatever their device number. Their byte 3 is data, not a software ID.
- **Software ID `0x0A`** in byte 3 marks a late reply to one of the plugin's own requests; it is dropped. HID++ 1.0 register replies and both error classes (sub-ID `0x80` and above) are dropped too.
- **Any other software ID** is another HID++ application's traffic (software ID 1 is the kernel's `hid-logitech-hidpp`). It reaches `event`, where it only triggers the setting re-read below; nothing else handles it. Device notifications carry software ID 0.
- **Device numbers `1..=6`** go to the receiver child in that slot; everything else goes to the device that read it.

**Setting changes.** A setting the device can change on its own (a key combination, another host, another application) is re-read when the device announces it, and `event` returns `state_changed`. The broadcast path only reads; it never writes a setting back. The table `SETTING_BROADCASTS` in [`lib/hidpp2.lua`](../lib/hidpp2.lua) lists each feature with the reports that announce a change and the read that follows:

| Feature | Announcement (software ID 0) | Re-read |
| --- | --- | --- |
| K375S_FN_INVERSION (`0x40A3`) | any long report | getGlobalFnInversion for host `0xFF` |
| EXT_REPORT_RATE (`0x8061`) | function `0x00` | getReportRate for the device's connection type |

A report on one of these features from another software ID is a reply to another application, which may have changed the setting, so any function triggers the same re-read. The re-read report rate reaches the host through `read_status`, which returns the selected `report_rate` choice.

**Unknown values.** A wire value the plugin cannot decode (a battery status or flag, a coarse battery level, a keyboard country, a paired device kind, an LED zone location, a report rate outside the advertised list) falls back to its neutral value and is logged once per device and value.

See [HID++ 1.0](hidpp1.md) for the receiver notifications.

---

## Notes

- The register and feature semantics of bytes 2-3 are generation-specific; this page intentionally documents only the shared frame, routing, and multiplexing rules.
- The CRC applies only to onboard-profile flash sectors, never to wire frames; HID++ frames carry no checksum.
