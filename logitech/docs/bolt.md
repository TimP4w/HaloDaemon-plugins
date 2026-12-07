# Logi Bolt receiver

The Logi Bolt receiver (USB product ID `C548`) pairs up to six devices over Bluetooth Low Energy. It speaks [HID++ 1.0](hidpp1.md) registers like the Unifying receivers, but its pairing records, its pairing flow and part of its notifications differ. Paired devices speak [HID++ 2.0](hidpp2.md) through the receiver and are driven exactly like Unifying children.

Code: [`lib/bolt.lua`](../lib/bolt.lua). Receiver initialization, the `0x41` handling and the dispatch of the pairing callbacks live in [`lib/hidpp2.lua`](../lib/hidpp2.lua). See [protocol.md](protocol.md) for the frame format.

**Credits:** register layouts as published by the [Solaar](https://github.com/pwr-Solaar/Solaar) project (GPL-2.0-or-later).

---

## 1. Registers

All addressed to the receiver itself (`devnum = 0xFF`). `r[n]` is the n-th byte after the register address of the reply.

| Register | Access | Request | Reply |
|----------|--------|---------|-------|
| `0x0000` notification flags | read / write short | 3 bytes | wireless `0x000100`, software-present `0x000800` |
| `0x0002` connections | write short | `[02 00 00]` | one `0x41` per paired device, then the acknowledgement |
| `0x02B5` sub `0x50 + slot` pairing record | read long | `10 FF 83 B5 5n 00 00` | `r[1]` low nibble kind, bit 5 encrypted, bit 6 offline; `r[2..3]` wpid **little-endian**; `r[4..7]` unit ID |
| `0x02B5` sub `0x60 + slot` codename | read long | `10 FF 83 B5 6n 01 00` | `r[1]` chunk `01`, `r[2]` name length, `r[3..15]` the first 13 name bytes |
| same, second chunk | read long | `10 FF 83 B5 6n 02 00` | `r[1]` chunk `02`, `r[2..15]` the next 14 name bytes |
| `0x00C0` discovery | write short | start `[window, 01, 00]`, cancel `[window, 02, 00]` | acknowledgement |
| `0x02C1` pairing | write long | pair `[01, 00, address×6, authentication, entropy]`, cancel `[02]`, unpair `[03, slot]` | acknowledgement; error `0x05` = no free slot |

Replies to `0x02B5` are matched by the sub-register byte, and a codename chunk also by its chunk byte, so a late reply for one slot is never taken for another. The slot reads go out one after another.

---

## 2. Paired devices

`enumerate_controllers` reads the pairing record of slots 1 to 6 in order, each followed by its codename:

- A record read that fails (the receiver answers `0x8F`) is an empty slot.
- The codename is the first chunk's name bytes; a length above 13 reads the second chunk for up to 14 more. A failed second read keeps the first 13 bytes. The child is named `Logitech <codename>`.
- The type comes from the kind nibble, decoded as for Unifying ([HID++ 1.0](hidpp1.md) §2).
- The unit ID is the child's serial and identity (`logitech-<unit ID>`). An all-zero unit ID identifies nothing: the child has no serial and is keyed by wpid and slot.
- After a re-pair the same unit can sit in two slots. Children are folded by unit ID: one child per unit, the slot whose link is up when only one of them is, else the lower slot.
- A slot whose link state no announcement has set takes it from the record's offline bit.

Each child record carries `extra = { wpid, kind }`, like a Unifying child.

At initialization the plugin sets the notification flags and writes `0x0002 [02 00 00]` as for every receiver ([HID++ 1.0](hidpp1.md) §2); the receiver sends one `0x41` per paired device and acknowledges the write after the last one, and initialization collects them until that acknowledgement. The slot count comes from [`lib/receivers.lua`](../lib/receivers.lua); the Unifying slot-count register is not read.

`unpair(dev, slot)` writes `0x02C1 [03, slot]` and waits for the acknowledgement; the child leaves the slot list only then.

---

## 3. Notifications

`p[n]` is the n-th byte after the sub-ID (`p[0]` is report byte 3). All but `0x41` come from device number `0xFF`; [protocol.md](protocol.md) §5 routes them to the receiver root.

| Sub-ID | Meaning | Layout |
|--------|---------|--------|
| `0x41` | device connection | device number = slot; `p[0]` link protocol (`0x10` Bolt); `p[1]` low nibble kind, bit 6 offline; `p[2..3]` wpid little-endian. Handled as for Unifying. |
| `0x4F` | discovered device | `p[0..1]` counter, little-endian; `p[2]` part. Part 0: `p[4]` kind, `p[5..6]` wpid, `p[7..12]` address, `p[15]` authentication. Part 1: `p[3]` name length, `p[4..]` name. |
| `0x4D` | passkey | `p[1..6]` ASCII digits, NUL-padded |
| `0x53` | discovery status | `p[1]` non-zero is an error code |
| `0x54` | pairing status | `p[1]` non-zero is an error code; otherwise `p[0] = 0x02` is success, with the new slot in `p[8]` |

---

## 4. Pairing

The pairing callbacks map the flow onto the API 1.1 pairing contract (`docs/lua-api.md` in the plugin repository):

| Step | Wire | `pairing_status` |
|------|------|------------------|
| `start_pairing(dev, timeout)` | read the flags; write them with wireless and software-present added; write `0x00C0 [window, 01, 00]`, the window being the timeout capped at 60 s | `discovering` |
| a `0x4F` details frame and a `0x4F` name frame with the same counter, in either order | — | `discovering`, the device added to `candidates` as `{ id = <address in hex>, name = "Logitech <name>", kind }` |
| `pair_candidate(dev, id)` | write `0x02C1 [01, 00, address, authentication, entropy]`; entropy is 20 for a keyboard, 10 otherwise; slot `00` lets the receiver choose | `discovering`, no candidates |
| `0x4D` | — | `passkey`: `{ digits }` when bit 0 of the candidate's authentication is set (type the digits on the keyboard, then Enter); otherwise `{ clicks }`, the passkey's value as ten bits, most significant first, `1` right and `0` left, then both buttons together |
| `0x54` success | restore the flags; write `0x0002 [02 00 00]` | `paired`; `event` also returns `children_changed` |

A device discovered again under a new counter is listed once. Discovery frames arriving after a candidate was chosen, and passkeys arriving before, are ignored. Every status change returns `state_changed = true` from `event`.

**Ending without a pairing.** `stop_pairing`, a `0x53` or `0x54` error, a refused write, a malformed passkey and the 90 s session limit all send the cancel for the current phase — `0x00C0 [window, 02, 00]` while discovering, `0x02C1 [02]` once a candidate was chosen — and then write back the notification flags read at the start. `stop_pairing` returns to `idle`; every other end reports `error`. A refused `0x00C0` or `0x02C1` write also fails the callback; error `0x05` reads "no free pairing slot on the receiver". Pairing error `0x01` reads "the device did not answer in time"; other codes are reported by number. The session limit is checked whenever `event` or `pairing_status` runs.

---

## 5. Parameters

| Parameter | Value |
|-----------|-------|
| Pairing slots | 6 |
| Discovery window | the requested timeout, 1–60 s |
| Session limit | 90 s |
| Entropy | 20 for a keyboard (kind `1`), 10 otherwise |
| Click passkey | 10 bits, most significant first |

---

## Unverified on hardware

No Bolt receiver has been tested with this plugin. Everything on this page rests on published reverse-engineered layouts only, in particular:

- the pairing-record and codename layouts of `0x02B5`, including the little-endian wpid and the second codename chunk;
- that the `0x0002 [02 00 00]` acknowledgement follows the last `0x41`;
- the `0x4F`, `0x4D`, `0x53` and `0x54` layouts, and the success marker `p[0] = 0x02` with the slot in `p[8]`;
- the discovery cancel `[window, 02, 00]` and the pairing cancel `[02]`;
- the passkey method chosen by authentication bit 0, the entropy values, and the click order;
- the meaning of pairing error `0x01`.
