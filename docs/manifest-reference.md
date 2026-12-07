# Plugin manifest reference

`plugin.yaml` describes a plugin without running its Lua code. HaloDaemon reads
and validates this file before the plugin can be enabled.

Publication adds archive digests to the repository's signed `catalog.yaml`;
they never belong in a plugin manifest.

## Package layout

```text
my_plugin/
├── plugin.yaml
├── main.lua
├── test.lua              optional
├── lib/
│   └── protocol.lua      optional package-local modules
├── docs/
│   └── protocol.md
└── assets/               optional images
```

The directory name must equal the manifest `id`. Lua modules under `lib/` can
be loaded with `halod.require("lib.protocol")`. A module cannot load files from
outside its own package.

## Basic device plugin

```yaml
id: example_ring
name: Example Ring
version: 1.0.0
api: "1.0"
license: GPL-3.0-or-later
platforms: [linux, windows]
capabilities: [lighting]

devices:
  - vendor: Example
    model: Ring 12
    type: led_strip
    match:
      hid: { vid: 0x1234, pid: 0x5678 }

transports:
  hid: { report_size: 64, timeout_ms: 1000 }
```

## Top-level fields

| Field | Meaning |
|---|---|
| `id` | Required package ID. It must match the directory name. |
| `type` | `device`, `integration`, `effect`, or `lcd`. Default: `device`. |
| `experimental` | Marks an unfinished or not-yet-validated plugin in the GUI. Default: `false`. |
| `name` | Display name. |
| `author` | Plugin author. |
| `version` | Required semver version. Bump it whenever the package changes; publication refuses changed content under an already published version. |
| `api` | Required plugin API, `<major>.<minor>`. See [Plugin API version](#plugin-api-version). |
| `license` | License name or SPDX identifier. |
| `description` | Short description. |
| `entry` | Entry script. Default: `main.lua`. |
| `platforms` | Any of `linux`, `windows`, and `macos`. Empty means all platforms. |
| `capabilities` | Everything this package may expose at runtime. |
| `devices` | Hardware entries for a device plugin. |
| `transports` | Transport settings and access limits. |
| `requirements` | Explicit command or Linux kernel-module dependencies that cannot be inferred. |
| `dynamic_children` | Allows `enumerate_controllers()` to create child devices. |
| `config` | User-editable settings. |
| `setup` | Optional host-rendered integration setup flow. |
| `effects` | Effects provided by an effect plugin. |
| `effect_assets` | Optional effect thumbnails. |
| `widgets` | LCD widget declarations for an `lcd` package. |
| `presets` | Declarative LCD template JSON files for an `lcd` package. |
| `logo` | Optional filename under `assets/`. |
| `provides` | Namespaced latest-value records published by this package. |
| `consumes` | Records this package may read; `host.sensors.*` is the only wildcard. |
| `translations` | Plugin-owned locale catalogs used by translatable manifest fields. |

Unknown fields are rejected. A plugin manifest does not have a `compatibility`
field or a flat device `transport` field.

Translation catalogs are scoped to their package. Locale resolution tries the
exact locale, its base language, English, then the manifest's fallback text:

```yaml
translations:
  it:
    plugin.name: Plugin di esempio
    plugin.description: Descrizione localizzata del plugin.
    widgets.date.name: Data
```

The host recognizes `plugin.name` and `plugin.description` for package cards.
Button-based integration setup uses `setup.auth.title` and the zero-based
`setup.auth.instructions.<index>` keys. Widget code can resolve any additional
package key with `ctx:translate(key, fallback)`.

## Shared snapshot data

```yaml
provides:
  - key: telemetry.current
    stale_after_ms: 900000
    min_notify_interval_ms: 1000
consumes: [telemetry.current, host.sensors.*, host.media.playback, host.environment]
```

Provided keys must begin with the package id. Cross-plugin and `host.*` reads
are shown as user-approved authority. Host sensors are individual records plus
`host.sensors.catalog`; fan curves, device state, LCD widgets, and lighting
effects all consume that same host cache. Audio remains a dedicated sampled stream.

### Widget fields

`widgets` is valid for `type: lcd`. Widget IDs become `<plugin-id>:<id>` in the
daemon catalog.

| Field | Meaning |
|---|---|
| `id` | Widget ID within the package. |
| `name` | Display name shown in the widget library. |
| `name_key` | Optional key in `translations`; `name` remains the fallback text. |
| `icon` | Required SVG filename under `assets/`; also available to `draw_asset`. |
| `assets` | Additional SVG filenames under `assets/` available only to this widget through `draw_asset`. |
| `params` | Editor parameters passed to the widget callbacks. |
| `resize` | `uniform` or `box`. |
| `default_scale` | Initial editor scale. |
| `min_scale` | Smallest editor scale. |
| `default_aspect` | Initial height-to-width ratio for a `box` widget. |
| `auto_width_param` | Text parameter that grows the widget horizontally. |
| `param_visibility` | Conditional visibility rules for editor parameters. |
| `uses_color` | Adds the shared widget color control. |
| `uses_font` | Enables host-rendered text and its style parameters. |
| `font_controls` | Whether the shared font and style controls are editable. Default: `true`. |
| `default_font` | Initial installed system font family. Requires `uses_font`. |
| `fixed_text_weight` | Host-enforced `normal`, `semibold`, or `bold` weight. Requires `font_controls: false`. |
| `updates` | Update interval and live-data dependencies. |

An `updates` map accepts `interval_ms`, `data`, and `audio`. Every key in
`data` must also appear in the package-level `consumes` list. `data_when` and
`audio_when` can gate those dependencies with the same enum
condition syntax as parameter visibility. A visibility rule maps a target
parameter to an enum source and required value, for example
`fill: { param: variant, equals: bar }`.

The host owns the `opacity` and `scale_y` parameters and adds them to every
widget's editor panel, so a widget cannot declare either id; it would be
handed the host's value (`opacity` is stored as 0-100) rather than its own.
The host applies `opacity` when compositing the rendered widget; don't fold it
into the drawing. Widget rotation is likewise a host control, not a parameter.

Widget asset names must be bare `.svg` filenames. Every file is parsed during
manifest validation and subject to per-file, per-widget, and package limits.
The renderer rasterizes declared assets into bounded resize buckets; an
undeclared name passed to `draw_asset` returns `false`.

### Preset fields

`presets` is valid for `type: lcd`. Each entry declares `id`, `name`, and a JSON
`file` under `assets/`. Preset IDs become `<plugin-id>:<id>` in the daemon
catalog, and every referenced layout is validated before it is offered.

## Linux device access

Plugins do not carry raw udev text. HaloDaemon derives safe `uaccess` rules
from the manifest's existing hardware authority: HID matches produce `hidraw`
rules, USB matches produce USB-device rules, and a declared USB transport also
produces USB-device rules for its primary HID match and companion devices.
SMBus matches produce no rule by default: `bus: chipset` scopes access to the
Intel/AMD chipset SMBus drivers, while `bus: gpu` produces PCI-vendor-scoped
rules from `pci_match`. This keeps discovery, runtime authority, and Linux
access in one declaration.

Print the daemon baseline plus all currently installed plugin rules at runtime:

```sh
halod udev-rules
```

## Capabilities

Supported names are:

```text
lighting, lighting_division, cooling, sensors, battery, connection, dpi,
key_remap, keyboard_layout, onboard_profiles, lcd, equalizer,
pairing, controls
```

This list is the package's maximum capability set. `initialize()` may return a
smaller set for a specific model.

`lighting` is the color capability. Its runtime descriptor contains device-local
lighting channels, each with an ID, label, topology, and LED count. `apply` and
`write_frame` drive them. There is no separate `rgb` capability.

`lighting_division` lets a controller expose chain outputs (chained ARGB hubs,
fan headers). It marks a channel `chainable = true` in `initialize()`; the user
composes it from links, and hardware accessories may additionally be detected at
runtime via `detect_accessories`. Composed frames arrive through the same
`write_frame(dev, channel_id, bytes)` callback. A chain output that also carries
a fan header names it with `cooling_channel` — see
[lua-api.md](lua-api.md#chain-outputs-and-fan-ownership) for the ownership rule.

`cooling` is the multi-channel cooling capability, covering both fans and pumps;
there is no separate `fan` capability. Its runtime descriptor contains
device-local channel IDs, labels, `fan`/`pump` kind, and whether each channel
can be controlled.

Device settings such as report rate, sleep timeout, debounce, sidetone, and
similar controls use the generic `controls` capability. Model them as choice,
range, boolean, or action descriptors instead of adding standalone capability
names. A choice or range descriptor may carry `visible_when = { key, equals }`:
the control is shown only while the sibling control `key` (a choice's selected
index, a range's value, or a boolean as `0`/`1`) is one of `equals`.

## Device entries and matches

Each device needs `vendor`, `model`, and exactly one nested `match` entry.
`name`, `type`, and `control_layout` are optional.

| Match | Main fields |
|---|---|
| `hid` | `vid`, `pid` or `pids`; optional `usage_page`, `usage`, `interface`, `max_bytes_per_sec`, `event_report_ids` |
| `usb` | `vid` and `pid` (or `pids`); optional `interface` (default `0`), `serial`, `max_bytes_per_sec` |
| `smbus` | `bus`, `addresses`; optional `extra_addresses`, `pre_scan`, `probe`, `pci_match`, `max_bytes_per_sec` |
| `command` | Exact executable name |
| `amd_smn` | `any: true` |
| `lpcio` | `chip_ids`, or `any: true` |

Use `hid: { any: true }` only when matching every HID device is intentional.
Do not combine `any: true` with VID/PID fields.

A `hid` match without `pid`/`pids` matches every product of that `vid`,
narrowed by `usage_page`/`usage` when given. A node whose OS reports a zero
usage page or usage passes that filter. Catalog recommendations use only
entries with product IDs.

A node goes to the entry that names its product ID before any vendor-wide
entry, across all enabled plugins and regardless of load or declaration order;
among entries of the same kind, plugins are tried in load order and a plugin's
entries in declaration order. When several HID collections of one device match,
the collection matched by an entry naming the product ID is the one opened. A
plugin that rejected the node with `{ ok = false, retry = false }` is skipped
and the node goes to the next matching plugin. `dev.match.vendor_wide` tells the
plugin which kind of entry matched.

`event_report_ids` lists the input report IDs (the first byte of each report)
the plugin receives. Every other input report on that node is dropped before it
reaches `event()`, any read method, or the log, and `get_input_report` refuses
other IDs. Declare it whenever the node can also carry user input, such as a
Bluetooth keyboard whose single node carries both typing and vendor reports.
Without it, every input report reaches the plugin. An empty list is rejected.

SMBus `bus` is `chipset` or `gpu`. `probe` is `quick`, `read_byte`, or `none`.
A GPU match also needs at least one `pci_match` entry.

USB discovery keeps the bus, port path, address, interface, and serial. This
keeps identical VID/PID devices separate. A USB match may use `pids` for a
device family (like `hid`), `serial` to bind to one unit, and
`max_bytes_per_sec` to cap that device's write rate.

### Control layout

`control_layout` places the Controls tab's category cards on a grid. Omit it and
every category gets its own full-width row, alphabetically.

```yaml
devices:
  - vendor: SteelSeries
    model: Arctis Nova Pro Wireless
    control_layout:
      - { category: Microphone, order: 0, column: 0 }
      - { category: Noise Cancelling, order: 1, column: 1 }
```

| Field | Meaning |
|---|---|
| `category` | Matches a control's `category` (`""` ⇒ `Settings`). |
| `order` | Placement order across categories. Default: `0`. |
| `column` | 0-based start column. Default: `0`. |
| `span` | Width in columns. Default: `1`. |

The grid is as wide as the furthest `column + span`. Entries are placed in
`order`; one that would overlap or overflow the current row starts a new one. A
category with no entry (or one whose controls the device does not report) is
appended as its own full-width row, so a layout may name fewer categories than
the plugin declares.

## Plugin API version

`api` names the host API the package is written against. HaloDaemon loads a
package only when the major version matches its own and the minor version is
not newer. Publication keeps the newest version of each package for every
`api` value it has used, so an older HaloDaemon still finds a compatible build.

The current host API is `1.1`. Features marked "API 1.1" in the
[Lua API reference](lua-api.md) need `api: "1.1"`.

Raise the minor version when the package starts using a host feature added in
that minor release. A major version changes only when HaloDaemon breaks the Lua
API or manifest format.

## What a plugin uses

A plugin can only reach what its manifest declares. HaloDaemon derives the list
below from those declarations, shows it to the user, and enforces it at every
transport open and sandbox global:

| Shown as | Declared by |
|---|---|
| HID | a `hid` device match or `transports.hid` |
| USB | a `usb` device match or `transports.usb` |
| SMBus | an `smbus` device match |
| hwmon | an `hwmon` match or `transports.hwmon` |
| LPC I/O | `transports.lpcio` |
| AMD SMN | `transports.amd_smn` |
| Commands | `transports.command` |
| Network | `transports.tcp`, `transports.http`, `transports.udp`, setup discovery, or OAuth setup |
| Secure storage | a `secure: true` config field or OAuth setup |
| Audio routing | `transports.audio_routing: {}` |

`os.time()` and `os.clock()` are always available.

## Host requirements

The host automatically checks command-transport executables, PawnIO for its
Windows hardware transports, Linux I2C access for SMBus matches, and hwmon
presence and permissions for the hwmon transport. Plugins must not repeat those
requirements.

An external command used by a non-command integration and a plugin-specific
Linux kernel module can be declared explicitly:

```yaml
requirements:
  - kind: kernel_module
    name: i2c-dev
    platforms: [linux]
  - kind: command
    name: pactl
    platforms: [linux]
```

Supported kinds are `command` and `kernel_module`. Kernel modules must declare
`platforms: [linux]`. Explicit requirements block activation when missing.

## Transport settings

### HID

```yaml
transports:
  hid:
    report_size: 64
    timeout_ms: 1000
    feature_report: false
    companion: { usage_page: 0xff00, usage: 2 }
    udev_vendor_wide: false
```

`report_size: 0` means raw writes with no padding. A companion is a second HID
collection on the same physical device. `udev_vendor_wide: true` makes the
generated Linux udev rules grant every hidraw node of each declared HID vendor
ID, not only the listed product IDs, over USB and over Bluetooth (matched by the
kernel HID device name `0005:<VID>:*`); device matching is unchanged.

### USB

```yaml
transports:
  usb:
    devices:
      - id: primary
        interface: 1
        alternate_setting: 0
        endpoints:
          - address: 0x02
            type: bulk
            max_transfer_size: 4194304
            max_timeout_ms: 10000
          - address: 0x81
            type: interrupt
            max_transfer_size: 64
            max_timeout_ms: 1000
        control:
          max_transfer_size: 64
          max_timeout_ms: 1000
          requests:
            - { request_type: 0x21, request: 0x09 }

      - id: companion
        vid: 0x1234
        pid: 0x5679
        interface: 0
        control:
          max_transfer_size: 256
          max_timeout_ms: 1000
```

There must be one device named `primary`. It uses the matched device's VID and
PID, so it must not declare its own. Other named devices are companions and
must declare a VID and PID.

`interface` may be omitted when an endpoint uniquely identifies the interface.
Set it explicitly when the device has several possible interfaces.

Every endpoint is an allowlist entry. Its address also sets its direction:
`0x01..0x0f` are OUT and `0x81..0x8f` are IN. The type is `bulk` or
`interrupt`. Calls that exceed the size or timeout limits fail. USB control
transfers are disabled unless the device has a `control` block. When `requests`
is set, only those `request_type`/`request` pairs are allowed; leave it out to
allow any request.

### TCP

```yaml
transports:
  tcp:
    host_key: host
    port_key: port
    timeout_ms: 5000
    allow_private: false
```

`host_key` and `port_key` name fields under `config`. Set `allow_private: true`
only when the integration must connect to loopback, private, or link-local
addresses.

### Serial

A serial/COM byte stream for integrations that talk over a UART or USB-serial
adapter.

```yaml
transports:
  serial:
    port_key: serial_port   # config field holding the selected port
    baud: 115200
    data_bits: 8            # 5–8
    parity: none            # none | odd | even
    stop_bits: 1            # 1 | 2
    read_timeout_ms: 1000
    dtr: true               # optional initial line states
    rts: false
    flush_on_open: true
    reconnect: true         # reopen after an I/O failure
    events: true            # deliver unsolicited bytes to event()
    max_bytes: 65536        # per read/write and event-queue bound
config:
  fields:
    - { key: serial_port, label: Port, kind: serial_port }
```

`port_key` names a `config` field of kind `serial_port`, which the GUI renders as
a dropdown of the host's ports. Prefer a replug-stable `/dev/serial/by-id/...`
value. See [docs/transports/serial.md](../../HaloDaemon/docs/transports/serial.md)
for the runtime contract and line-control operations.

### HTTP

A scoped HTTP client for integrations.

```yaml
transports:
  http:
    host_key: host
    origins: ["https://{host}", "https://api.example.com"]
    methods: [GET, POST]
    max_request_bytes: 65536
    max_response_bytes: 1048576
    max_timeout_ms: 10000
    max_concurrency: 4
    allow_private: false
    tls:
      profile: custom-ca
      ca_der_base64: <base64 DER trust anchor>
      verify_identity: bridge_id
      certificate_identity: webpki
```

`origins` is an exact `scheme://host[:port]` allowlist, no wildcards. An origin
whose address isn't known at authoring time uses the literal token `{host}`,
resolved at runtime from the config field named by `host_key`. `methods`
defaults to `[GET]`. The size, timeout, and concurrency ceilings default to
`64 KiB` / `1 MiB` / `10000 ms` / `4`. Set `allow_private: true` only when the
integration must reach loopback, private, or link-local origins.

`tls.profile` is `default` (public web PKI) or `custom-ca`. `custom-ca` trusts
exactly the plugin-shipped `ca_der_base64` DER root and **requires**
`verify_identity` to name a non-secure config field used as the TLS server name
while the socket still connects to the `host_key` address.
`certificate_identity` is `webpki` (standard SAN verification, the default) or
`subject-cn` (match one exact subject CN). Plugins cannot disable certificate
verification. An integration declares exactly one root transport, so `http`,
`tcp`, `serial`, and `hwmon` cannot appear together.

### UDP

A scoped connected-UDP capability (`halod.udp`). Like `http` it is a bounded
capability rather than a root transport, so it may accompany a device or an
integration. Datagrams may only reach the one
configured destination; there is no broadcast, multicast, or `send_to`.

```yaml
transports:
  udp:
    host_key: host          # config field holding the destination host
    port_key: port          # config field holding the destination port
    allow_private: false
    max_datagram_bytes: 65507   # 1–65507 (the UDP/IPv4 payload maximum)
    send_timeout_ms: 5000
    recv_timeout_ms: 5000
config:
  fields:
    - { key: host, label: Host, kind: host }
    - { key: port, label: Port, kind: port }
```

The destination is resolved once through the SSRF guard; set `allow_private:
true` only for a LAN device. See [docs/lua-api.md](lua-api.md) for `halod.udp`.

An optional `dtls` block wraps the socket in a DTLS 1.2 pre-shared-key session.
`halod.udp` is unchanged: the plugin sends and receives plaintext datagrams.

```yaml
transports:
  udp:
    host_key: host
    port_key: port
    dtls:
      profile: psk                # the only profile
      identity: client_id         # config field holding the PSK identity
      psk: client_secret          # secure config field holding the key
      psk_encoding: hex           # hex (default), base64, or raw
      ciphers: [TLS_PSK_WITH_AES_128_GCM_SHA256]
      session_idle_ms: 2500       # optional, 1–600000
config:
  fields:
    - { key: host, label: Host, kind: host }
    - { key: port, label: Port, kind: port }
    - { key: client_id, label: Client ID }
    - { key: client_secret, label: Client secret, secure: true }
```

`ciphers` must be non-empty and may contain `TLS_PSK_WITH_AES_128_GCM_SHA256`,
`TLS_PSK_WITH_AES_128_CCM`, and `TLS_PSK_WITH_AES_128_CCM_8`. The handshake runs
on the first `send`, bounded by `send_timeout_ms`. A failed send or receive ends
the session and the next `send` handshakes again; with `session_idle_ms`, so does
a `send` after a longer gap. When either credential is empty the plugin has no
`halod.udp`.

### Command

```yaml
transports:
  command:
    commands: [nvidia-smi]
```

Commands must be bare executable names. Paths and shell expressions are not
allowed. A `match.command` value must appear in this list. Every listed command
is checked automatically before activation.

### hwmon

Linux hwmon is an integration transport rather than a device match:

```yaml
type: integration
platforms: [linux]
transports:
  hwmon: {}
```

The host enumerates the collection and exposes only typed, path-free attribute
operations. It automatically checks for readable sensors and, for fan-capable
plugins, writable PWM attributes. An integration declares exactly one root
transport, so `hwmon` and `tcp` cannot appear together.

### AMD SMN and LPCIO

These Windows transports use explicit empty settings:

```yaml
transports:
  amd_smn: {}
  lpcio: {}
```

They expose typed operations only. Lua never receives a raw broker handle. On
Windows, PawnIO installation is checked automatically for these transports.

SMBus access is fully described by the device match and does not need a
separate transport block. The host automatically checks PawnIO on Windows and
Linux i2c-dev presence and permissions on Linux.

## Integration setup

Integrations that need discovery, connection details, or credentials declare
a typed `setup` block. Halo owns the modal, navigation, timeouts, retries, and
persistence; Lua only returns typed data from `validate(context)`,
`discover(context)`, and `pair(context)`.

```yaml
type: integration
setup:
  modes: [automatic, manual]
  discovery:
    mdns: ["_example._tcp.local."]
    ssdp: ["urn:example-org:device:controller:1"]
    tcp: ["127.0.0.1:6742"]
  auth:
    kind: button
    title: Put the controller in pairing mode
    instructions:
      - Hold its link button for five seconds.
      - Continue when its status light starts blinking.
```

`modes` contains `automatic`, `manual`, or both. Automatic mode requires at
least one mDNS service type, SSDP search target, or `tcp` endpoint. A `tcp`
endpoint is an `ip:port` literal that Halo probes with a short connect; it lists
only endpoints that accept the connection. Halo performs those network
protocols and passes normalized records to `discover`; the plugin does not get
a raw socket. Manual mode requires at least one non-secure config field.

`auth.kind` is one of:

- `none`: one Configure step, then Done. With automatic mode Halo scans as
  soon as setup opens and lists the candidates above the config form; choosing
  one fills the form.
- `button`: show fixed `title` and `instructions`, then invoke `pair` when the
  user starts pairing.
- `oauth2_pkce`: run OAuth2 Authorization Code with PKCE through a loopback
  callback. It requires HTTPS `authorization_url` and `token_url`, a
  `client_id`, optional `scopes`, and `access_token_key` plus optional
  `refresh_token_key`. Token keys must name secure config fields. Halo creates
  and verifies `state`, the PKCE verifier/challenge, callback, token exchange,
  and secure storage; Lua never implements the browser protocol.

An integration without `setup` is considered configured immediately, but it
still implements `validate(context)`. An integration that declares `setup` stays
unconfigured until the user completes it, even when every config field has a
default; the defaults prefill the setup form. Halo invokes validation before every
enable. A setup integration is enabled only after pairing and final validation
succeed.

## Config fields

```yaml
config:
  fields:
    - key: host
      label: Server address
      kind: host
      default: 192.168.1.10
      placeholder: openrgb.local
      help: Hostname or IP address of the server.
    - key: port
      label: Server port
      kind: port
      default: 6742
    - key: tls
      label: Use TLS
      kind: boolean
      default: false
    - key: mode
      label: Connection mode
      kind: enum
      options: [direct, proxy]
      default: direct
    - key: proxy_url
      label: Proxy URL
      kind: url
      default: ""
      visible_when: { field: mode, equals: proxy }
    - key: timeout
      label: Timeout
      kind: duration_ms
      default: 5000
      min: 100
      max: 30000
    - key: token
      label: API token
      kind: text
      default: ""
      secure: true
```

Config `kind` is `text`, `number`, `boolean`, `enum`, `host`, `port`, `url`, or
`duration_ms`. Enum fields require a non-empty `options` list. Number, port,
and duration fields may set `min` and `max`; ports are always restricted to
1–65535. URLs must be absolute HTTP(S) URLs.

`visible_when` uses sibling equality, matching widget parameter visibility.
`help` and `placeholder` are optional display text.

Lua receives booleans as booleans, numbers, ports, and durations as numbers,
and text, enum, host, and URL values as strings. Secure fields are masked in
the GUI and never cross IPC in plaintext.

## Effect plugins

An effect plugin uses `type: effect`, declares no devices or transports, and
lists one or more effects:

```yaml
type: effect
effects:
  - id: pulse
    name: Pulse
    kind: direct
    params: []
```

`kind` is `pixmap` or `direct`. See the [Lua API](lua-api.md#effect-api) for
callback names and parameters.

## Runtime descriptors

Device details that may change by model or firmware come from `initialize()`,
not from YAML. This includes lighting channels (including which of them are
chain outputs), controls, DPI limits, LCD size, cooling channels, keyboard
layouts, and chain accessories.

Set `dynamic_children: true` only when `enumerate_controllers()` creates
separate devices, such as receiver slots or GPUs. Each child needs a stable
`id`. An optional `key` is returned later as `dev.match.key`.

## Validation

Run a package check and its optional `test.lua` with:

```powershell
halod plugin-test .\my_plugin
```
