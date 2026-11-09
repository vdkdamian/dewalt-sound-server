# dewalt-sound-server

`dewalt-sound-server` is a small Swift 6 service that keeps one shared connection to a compatible
DeWalt radio and exposes it to a trusted local network. Bluetooth discovery, authorization, radio
protocol handling, serialized writes, persisted credentials, and bounded automatic reconnection
remain owned by the adjacent `dewalt-sound-kit` package.

The server uses Vapor **5.0.0-beta.4**, pinned exactly in `Package.swift`. It does not use Vapor 4
APIs. The local package dependency is `../dewalt-sound-kit`, which is the actual location in this
workspace.

> WebSocket status: Vapor 5.0.0-beta.4 has its WebSocket route, upgrader, concurrency API, and
> framework tests commented out with “Disable until we need it.” Consequently `GET /radio/events`
> currently returns `501 Not Implemented`. The server's ordered, bounded event distributor is
> implemented and tested, but it is intentionally not connected to an invented or Vapor 4 upgrade
> API. Upgrade to a later verified Vapor 5 prerelease once Vapor restores a supported server API.

## Architecture

- `Application` configures Vapor 5, routes, logging, and lifecycle hooks.
- `RadioService` is one actor owning one `RadioBluetoothController`. It tracks desired connection
  intent, forwards commands, implements release expiry, maps kit state into network DTOs, and
  distributes events through per-client `AsyncStream` buffers capped at 32 messages.
- HTTP route closures decode typed `Content` values and map kit errors to HTTP statuses.
- `DeWaltSoundKit` remains the only component that imports CoreBluetooth or talks to BlueZ/D-Bus.

The Bluetooth startup path is asynchronous. Vapor can serve `/health` while the adapter or radio is
off. Shutdown cancels release/event tasks, finishes event subscribers, intentionally disconnects the
radio, and then lets Vapor complete graceful shutdown.

## Requirements and supported targets

- Swift 6.4 (required by Vapor 5.0.0-beta.4)
- macOS 26.2 or later for this Vapor prerelease
- Linux x86-64 or ARM64 with a Swift 6.4 toolchain
- Raspberry Pi OS Lite 64-bit on ARM64 is a deployment target, but physical hardware and binary
  compatibility have not yet been validated

Vapor beta.4 brings a significant dependency graph. Release-build resident memory must be measured
on the actual Pi Zero 2 W before claiming it fits comfortably in 512 MB.

## Development

From this directory:

```bash
swift package resolve
swift build
swift test
swift run dewalt-sound-server
```

The server binds to `127.0.0.1:8080` by default. For another LAN device to connect, explicitly use
`HOST=0.0.0.0` and strongly consider setting `API_TOKEN`.

Tests inject an actor-based `RadioServing` mock and require no adapter or physical radio. The test
suite uses Vapor 5's `VaporTesting` module. The adjacent kit has its own mock-transport tests for
unexpected disconnection, reconnection, intentional disconnect, authorization, and write ordering.

## Configuration

| Variable | Default | Meaning |
|---|---:|---|
| `HOST` | `127.0.0.1` | HTTP bind hostname/address |
| `PORT` | `8080` | HTTP port, 1–65535 |
| `LOG_LEVEL` | `info` | `trace`, `debug`, `info`, `notice`, `warning`, `error`, or `critical` |
| `RADIO_AUTO_CONNECT` | `true` | Resume the kit's built-in reconnect policy on startup |
| `RADIO_RELEASE_TIMEOUT` | unset | Optional release expiry in seconds, 1–86400; unset means indefinite |
| `API_TOKEN` | unset | Optional bearer token for mutation endpoints and `/radio/events` |

Tokens are never logged. `/health` is always public and only reports server health plus whether the
radio is connected. Read-only radio endpoints are unprotected in this first local-network version;
control endpoints require `Authorization: Bearer <token>` whenever `API_TOKEN` is set. Do not expose
this plaintext HTTP server directly to the public internet.

## HTTP API

| Method | Path | Description |
|---|---|---|
| `GET` | `/health` | Server health, independent of BLE state |
| `GET` | `/radio` | Connection and radio state snapshot |
| `GET` | `/radio/connection` | BLE and desired connection state |
| `GET` | `/radios` | Discovered radios plus the persisted selected identifier |
| `POST` | `/radios/discover` | Begin kit discovery |
| `POST` | `/radios/discovery/stop` | Stop discovery |
| `POST` | `/radio/connect` | Connect to a discovered UUID |
| `POST` | `/radio/disconnect` | Intentionally disconnect and suppress reconnect |
| `POST` | `/radio/reconnect` | Resume the kit's built-in reconnect policy |
| `POST` | `/radio/release` | Disconnect and suppress reconnect indefinitely or until expiry |
| `POST` | `/radio/authorization` | Submit the four-digit code shown by the radio |
| `POST` | `/radio/state/refresh` | Ask the radio for its current state |
| `POST` | `/radio/volume` | Set volume, 0–31 |
| `POST` | `/radio/source` | Set `fm`, `dab`, `am`, `auxiliary`, `bluetooth`, or `off` |
| `POST` | `/radio/equalizer` | Set bass, middle, and treble, each 0–8 |
| `POST` | `/radio/fm/tune` | Tune using hundredths of MHz, e.g. `9870` |
| `POST` | `/radio/fm/scan` | Scan FM upward or downward |
| `POST` | `/radio/dab/scan` | Start a DAB scan |
| `POST` | `/radio/dab/stations/refresh` | Request the DAB station list |
| `POST` | `/radio/dab/station` | Select a DAB station index |
| `GET` | `/radio/events` | Reserved WebSocket endpoint; 501 on Vapor 5.0.0-beta.4 |

Examples:

```bash
curl http://127.0.0.1:8080/health
curl http://127.0.0.1:8080/radios

curl -X POST http://127.0.0.1:8080/radios/discover \
  -H 'Authorization: Bearer YOUR_TOKEN'

curl -X POST http://127.0.0.1:8080/radio/connect \
  -H 'Content-Type: application/json' \
  -H 'Authorization: Bearer YOUR_TOKEN' \
  -d '{"radioID":"00000000-0000-0000-0000-000000000000"}'

curl -X POST http://127.0.0.1:8080/radio/volume \
  -H 'Content-Type: application/json' \
  -H 'Authorization: Bearer YOUR_TOKEN' \
  -d '{"volume":12}'

# Indefinite release; reconnect only after POST /radio/reconnect.
curl -X POST http://127.0.0.1:8080/radio/release \
  -H 'Authorization: Bearer YOUR_TOKEN'

# Per-request release duration overrides RADIO_RELEASE_TIMEOUT.
curl -X POST http://127.0.0.1:8080/radio/release \
  -H 'Content-Type: application/json' \
  -H 'Authorization: Bearer YOUR_TOKEN' \
  -d '{"durationSeconds":300}'
```

Release disables the server's reconnect intent before disconnecting and remains in that state until
explicit reconnection or configured expiry. There is no competing server-side reconnect loop; the
service resumes the kit's existing policy. Direct iPhone BLE fallback is still impossible when the
iPhone cannot reach the server to request release.

## Event format

The event distributor assigns a monotonically increasing sequence number and emits an initial
`radio.snapshot`, followed by types including `radio.connection.changed`, `radio.volume.changed`,
`radio.source.changed`, `radio.equalizer.changed`, `radio.state.changed`, and `radio.error`.

```json
{
  "sequence": 42,
  "type": "radio.volume.changed",
  "data": { "volume": 12 }
}
```

Each future WebSocket client gets an independent newest-32-message buffer. A slow client therefore
cannot block radio communication or grow memory without bound. Actual WebSocket transport remains
blocked by Vapor beta.4 as described above.

## Raspberry Pi OS Lite 64-bit deployment

Build on an ARM64 Linux environment compatible with the target Pi OS release. Match the Pi's glibc
version or build against an older compatible userspace; an Ubuntu ARM64 build is not automatically
Raspberry Pi OS compatible. Also verify the produced ELF architecture, dynamic loader, linked
libraries, and Swift runtime availability:

```bash
file .build/release/dewalt-sound-server
ldd .build/release/dewalt-sound-server
```

On the Pi:

```bash
sudo apt update
sudo apt install bluez dbus avahi-daemon
sudo systemctl enable --now bluetooth dbus avahi-daemon
sudo useradd --system --home /var/lib/dewalt-sound-server --shell /usr/sbin/nologin dewalt-sound
sudo install -o root -g root -m 0755 dewalt-sound-server /usr/local/bin/dewalt-sound-server
sudo install -o root -g root -m 0644 deploy/dewalt-sound-server.service /etc/systemd/system/
sudo install -o root -g root -m 0644 deploy/dewalt-sound.service /etc/avahi/services/
```

Create `/etc/dewalt-sound-server` (mode `0600`, root-owned):

```dotenv
HOST=0.0.0.0
PORT=8080
LOG_LEVEL=info
RADIO_AUTO_CONNECT=true
RADIO_RELEASE_TIMEOUT=300
API_TOKEN=replace-with-a-long-random-local-token
```

Keep the Avahi XML port synchronized if `PORT` is not 8080. Avahi advertises
`_dewalt-sound._tcp` independently of BLE connectivity.

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now dewalt-sound-server
systemctl status dewalt-sound-server
journalctl -u dewalt-sound-server -f
```

The unit runs unprivileged, restarts after failures, sends SIGTERM for graceful shutdown, creates a
mode-0700 state directory, and applies a 350 MB memory ceiling. Standard BlueZ system-bus policy
normally permits the required `org.bluez` calls. Do not install the example D-Bus policy unless a
hardened image denies the service user; if needed, review
`deploy/org.bluez.dewalt-sound.conf.example`, install a suitably restricted policy under
`/etc/dbus-1/system.d/`, and reload D-Bus. Root is not otherwise required at runtime.

## Memory observation

Use a release build for measurements and observe RSS over hours, including reconnect cycles and
slow network clients:

```bash
ps -o pid,rss,vsz,etime,command -C dewalt-sound-server
systemd-cgtop
journalctl -u dewalt-sound-server --since '10 minutes ago'
```

The design has no database, worker processes, polling loop, or unbounded application buffers. Those
choices reduce risk but are not a substitute for measurement on the 512 MB device.

## CI and validation boundaries

The workflow builds and tests on native Ubuntu x86-64 and ARM64 runners with Swift 6.4 using:

```bash
swift build --build-tests
swift test --skip-build
```

CI configuration alone is not proof of Linux compatibility; only completed green runs count.
Hardware BLE behavior, Raspberry Pi OS/glibc compatibility, long-run memory stability, Avahi
discovery from iOS, and graceful shutdown with a live radio remain hardware/deployment validation
items.
