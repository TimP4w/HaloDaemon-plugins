# HID++ 1.0 - register protocol

The older, **register-based** half of [HID++](protocol.md). A flat address space of 9-bit *registers* read/written with sub-IDs `0x80`–`0x83`. Used by every receiver for pairing, device lists, and connection notifications, and by older paired devices for everything (§4). Modern feature-based devices use [HID++ 2.0](hidpp2.md) instead. The Bolt receiver's own registers and pairing flow are in [bolt.md](bolt.md).


Code: [`lib/hidpp1.lua`](../lib/hidpp1.lua) holds register access and paired-child enumeration; receiver initialization, pairing, the notification handling and HID++ 1.0 devices live in [`lib/hidpp2.lua`](../lib/hidpp2.lua). See [protocol.md](protocol.md) for the shared frame format.

**Credits:** Solaar (GPL-2.0-or-later): `hidpp10.py`, `receiver.py` by Daniel Pavel and contributors.

---

## Packet shape

A register access is a **short (7-byte) report** (`packet`, see [protocol.md](protocol.md) for the report sizes), except a long-register write (sub-ID `0x82`), which is a long report carrying 16 param bytes:

```
byte 0    0x10                report ID (HIDPP_SHORT)
byte 1    dd                  device number (0xFF = receiver itself; 1–6 = paired slot)
byte 2    sub-ID              0x80/0x81/0x82/0x83 (write/read × register bit 9)
byte 3    addr                register address low byte (R & 0xFF)
byte 4-6  p0 p1 p2            params, zero-padded to 7 bytes
```

A short register request's *reply* mirrors the reply payload size, not the request: the device-count register `0x0002` answers on the short collection, while the pairing-record register `0x02B5` answers with a long report on the long collection. The host reads both and matches by `(devnum, sub-ID)`, see [protocol.md](protocol.md).

---

## 1. Register access

Sub-ID encodes direction and register bit 9 (`read` / `write`). For register `R`: `sub_id = base | ((R >> 8) & 0x02)`, address = `R & 0xFF`. Every request is a short report with params padded to 3 bytes, except the long-register write.

| Op | Sub-ID base | Bytes sent | Notes |
|----|-------------|-----------|-------|
| Write, reg bit9=0 | `0x80` | `10 dd 80 <addr> p0 p1 p2` | acknowledged by a reply with the same sub-ID and address, or a `0x8F` error |
| Read,  reg bit9=0 | `0x81` | `10 dd 81 <addr> p0 p1 p2` | awaits reply |
| Write, reg bit9=1 | `0x82` | `11 dd 82 <addr> p0 … p15` | long report; acknowledged like a short write |
| Read,  reg bit9=1 | `0x83` | `10 dd 83 <addr> p0 p1 p2` | |

Registers (`v1/mod.rs`):

| Register | Const | Use |
|----------|-------|-----|
| `0x0000` | notification flags | 3-byte bitfield; read-modify-write at receiver init to add wireless `0x000100` and software-present `0x000800`; the write is skipped when both are already set |
| `0x0002` | device count | write `[0x02]` → receiver announces every paired slot with a `0x41`; read → paired count in reply **byte 1** |
| `0x02B5` | `REG_RECEIVER_INFO` | sub-param `INFO_RECEIVER 0x03` → receiver serial in bytes 2–5, pairing-slot count in byte 7; pairing records `INFO_PAIRING 0x20` / `INFO_EXTENDED_PAIRING 0x30` / `INFO_DEVICE_NAME 0x40`, each `+ devnum − 1` |
| `0x00B2` | `REG_RECEIVER_PAIRING` | open/close the pairing lock and unpair a slot (Unifying-style); see §2 |
| `0x00C0`, `0x02C1` | Bolt discovery, Bolt pairing | Bolt receiver only; see [bolt.md](bolt.md) |
| `0x0007`, `0x000D` | battery status, battery charge | read from a paired HID++ 1.0 device; see §4 |
| `0x00F1` | firmware info | param `0x01`/`0x02` = firmware major.minor / build, `0x03` = bootloader (not used) |

`INFO_DEVICE_NAME` replies `[selector, length, name…]`. Every paired device is named `Logitech <name>` from this record, so it is identified even while asleep; the plugin keeps no name table. Its type comes from the kind nibble of the pairing record. Each child record carries the wpid and the raw kind byte in `extra`, so the child sees them as `dev.match.wpid` and `dev.match.kind`.

---

## 2. Receiver operations

All addressed to the receiver itself (`devnum = 0xFF`).

### Receiver families

[`lib/receivers.lua`](../lib/receivers.lua) lists the receivers by USB product ID, each with its family name and the receiver protocol it speaks. The Bolt receiver (`C548`) speaks the Bolt protocol of [bolt.md](bolt.md); every other listed family uses the Unifying register protocol described here: Unifying (`C52B`, `C532`), Nano (`C518`, `C51A`, `C51B`, `C521`, `C525`, `C526`, `C52E`, `C52F`, `C531`, `C534`, `C535`, `C537`, and `C53E`, the Spotlight presenter's receiver) and LIGHTSPEED (`C539`, `C53A`, `C53D`, `C53F`, `C541`, `C545`, `C547`, `C54D`). The C534 Nano receiver pairs two devices, the others six. Each listed product ID has a receiver entry in `plugin.yaml` ahead of the vendor-wide entries. A receiver that is not listed answers the HID++ 2.0 ROOT probe of a vendor-wide entry with a HID++ 1.0 error and is declined (see [protocol.md](protocol.md)).

### Receiver initialization

1. Read the notification flags; write them back with wireless and software-present added, unless both are already set. The receiver sends `0x41` announcements only while the wireless flag is on.
2. Read `0x02B5` selector `0x03` for the pairing-slot count (not on Bolt, which always has six).
3. Write `0x0002 [02 00 00]`. The receiver answers with one `0x41` per paired slot (§3), then acknowledges the write. Initialization collects the announcements itself, recording each slot's link state, until the acknowledgement (or its `0x8F` error) arrives or the line stays quiet for the normal request budget ([protocol.md](protocol.md)). Other reports read meanwhile are deferred to `event`; an announcement that arrives after the acknowledgement takes the normal `0x41` path.

### Device count

Reading `0x0002` returns the paired count in reply **byte 1** (not byte 0). The count is not a dense bound: slots stay sparse after an unpair, so enumeration probes every slot up to the receiver's capacity.

### `paired_info(slot)` - pairing record for a slot (1-based)

1. Read `REG_RECEIVER_INFO` with param `[INFO_PAIRING + slot − 1]` → `10 FF 83 B5 (0x20+slot-1) 00 00`. Reply must be ≥ 8 bytes.
2. **WPID** is bytes `[3:5]` big-endian (Solaar `extract_wpid` preserves `pair[3:5]`). A WPID of `0x0000` or `0xFFFF` means the slot is empty → `None`.
3. Read `REG_RECEIVER_INFO` with param `[INFO_EXTENDED_PAIRING + slot − 1]` → the **serial**: 4 bytes at `ext[1:5]`, formatted as 8 hex chars. All-zero or all-`0xFF` is the unset sentinel (`parse_extended_serial` → `None`).

Byte 7 of the pairing record holds the kind in its low nibble: `1` keyboard, `2` mouse, `3` numpad (keyboard), `8` trackball and `9` touchpad (mouse), `0x0D` headset. `0` (unknown), `4` presenter, `7` remote, `0x0A` tablet, `0x0B` gamepad and `0x0C` joystick are published as `other`; any other value is published as `other` and logged once.

### Pairing - open lock / close lock / unpair

Writes to `0x00B2`. Opening the lock and unpairing wait for the acknowledgement: a `0x8F` error `0x05` (too many devices) reports that the receiver has no free pairing slot, and a child leaves the slot list only after its unpair is acknowledged. Closing the lock is not awaited. These receivers use the Unifying-style register and do not re-pair into an occupied slot; no Bolt discovery is involved.

| Operation | Bytes sent | Params |
|-----------|-----------|--------|
| Open pairing lock | `10 FF 80 B2 01 00 <timeout>` | `[0x01, 0x00, timeout_secs]` |
| Close pairing lock | `10 FF 80 B2 02 00 00` | `[0x02, 0x00, 0x00]` |
| Unpair slot | `10 FF 80 B2 03 <slot>` | `[0x03, slot]` (slot 1-based) |

While the lock is open the receiver emits `0x4A` lock-status notifications (§3) and, when a device pairs, its `0x41` connection notification under the new device number.

---

## 3. Notifications

The receiver emits unsolicited HID++ 1.0 notifications on the broadcast channel, keyed by device number `1..=6`. (This page describes the wire packet only, not the daemon's device-list reaction.)

### Device connection - `0x41`

Sent for **both** connect and disconnect, and once per paired slot after a `0x0002 [02]` write. Byte 1 is the slot, byte 3 the protocol, byte 4 the device info, bytes 5–6 the wpid (little-endian). In byte 4, the low nibble is the kind and bit `0x40` means link **not** established: set on power-off, clear on power-on. A missing byte 4 reads as not established.

The plugin keeps the last link state per slot; `pairing_status` reports a slot connected only while its last announcement had the link established. While the pairing lock is listening, an announcement with the link established for a slot that is not already paired completes the pairing.

An announcement for an unknown slot, or one with the link established, asks the daemon to rescan the receiver's children (`children_changed`); a known slot losing its link only updates its state. Requests are coalesced: after one is made, further announcements ask for nothing until the daemon's rescan calls `enumerate_controllers`, or for 5 s if no rescan follows. The burst that answers the `0x0002 [02]` write at initialization therefore costs one rescan, not one per paired slot.

Examples (trailing bytes vary per device):

| Bytes 4–6 | Meaning |
|---------|---------|
| `71 b0 40` / `72 99 40` | device 1 / 2 powered **off** (bit 0x40 set) |
| `b1 b0 40` / `b2 99 40` | device 1 / 2 powered **on** (bit 0x40 clear) |

### Pairing-lock status - `0x4A`

Emitted while a pairing lock is open/closing (`decode_pairing_lock(address, data)`). The "lock **open**" flag and the error code live in **two different bytes**, so an error code whose low bit is set (e.g. `0x03`) is never mistaken for the open flag:

- **`address` byte** (packet byte 3) - bit `0x01` set ⇒ lock open (listening for a device).
- **`data[0]`** (packet byte 4) - once the lock is closed, a **nonzero** value is a pairing error code. Ignored while the lock is open.

A close with code `0x00` means only that the lock closed without an error. The state becomes `paired` (and the plugin writes `0x0002 [02]` and rescans its children) only when a `0x41` with the link established for a new slot arrived while listening. A close while still listening with no such announcement is the error "no device paired before the pairing window closed"; a close after the host stopped pairing returns to `idle`.

| `data[0]` (lock closed) | Error |
|-------------------------|----------------|
| `0x00` | none |
| `0x01` | device-timeout |
| `0x02` | not-supported |
| `0x03` | too-many-devices |
| `0x06` | sequence-timeout |

---

## 4. HID++ 1.0 devices

A receiver child is pinged with the HID++ 2.0 ROOT getProtocolVersion request ([HID++ 2.0](hidpp2.md)). A device that speaks only HID++ 1.0 reads that request as an unknown register and answers with a `0x8F` error whose sub-ID echo is `0x00` and whose code is `0x01` (invalid sub-ID). Such a child is published as a HID++ 1.0 device: its name is `dev.match.name` and its type comes from `dev.match.kind`, both from the receiver's pairing records (§2), and it gets no feature walk. Any other error code on the ping (the receiver answering for a sleeping or unknown slot) keeps the child unpublished until the next scan.

### Battery

Two registers report the battery; `initialize` reads `0x000D` and then `0x0007` from the device (short reads, `10 dd 81 <reg> 00 00 00`). The first that answers is the one the device has, and the child declares the `battery` capability. Error `0x02` (invalid address) means the register is not implemented; any other error ends `initialize` as for a sleeping device. A device that refuses both has no battery.

| Register | Reply | Level | Status |
|----------|-------|-------|--------|
| `0x000D` charge | `[percent, _, state]` | `percent`; a value above 100 gives no reading | high nibble of `state`: `0x30` discharging, `0x50` charging, `0x90` full |
| `0x0007` status | `[level, charging, _]` | `0` → 0, `1` → 5, `3` → 20, `5` → 50, `7` → 100; any other value gives no reading | `charging`: `0` discharging, else `& 0x21 == 0x21` charging, else `& 0x22 == 0x22` full |

On `0x0007`, a full state reads as 100 whatever the level byte says, and a level of `0` while charging gives no reading. An unknown state is reported as `unknown` and logged once.
