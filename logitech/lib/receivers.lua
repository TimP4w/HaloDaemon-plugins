-- SPDX-License-Identifier: GPL-2.0-or-later
-- Logitech receiver families by USB product id, the receiver protocol each
-- speaks and the pairing slots each offers.

local MAX_SLOTS = 6

return {
  max_slots = MAX_SLOTS,
  families = {
    { name = "Logitech Unifying Receiver", protocol = "unifying", slots = MAX_SLOTS, pids = { 0xc52b, 0xc532 } },
    { name = "Logitech Nano Receiver", protocol = "unifying", slots = MAX_SLOTS, slots_by_pid = { [0xc534] = 2 },
      pids = { 0xc518, 0xc51a, 0xc51b, 0xc521, 0xc525, 0xc526, 0xc52e, 0xc52f, 0xc531, 0xc534, 0xc535, 0xc537,
        0xc53e } },
    { name = "Logitech LIGHTSPEED Receiver", protocol = "unifying", slots = MAX_SLOTS, pids = { 0xc539, 0xc53a,
      0xc53d, 0xc53f, 0xc541, 0xc545, 0xc547, 0xc54d } },
    { name = "Logi Bolt Receiver", protocol = "bolt", slots = MAX_SLOTS, pids = { 0xc548 } },
  },
}
