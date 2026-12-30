# DeWalt Sound Server

[![Linux CI](https://github.com/vdkdamian/dewalt-sound-server/actions/workflows/linux.yml/badge.svg?branch=main)](https://github.com/vdkdamian/dewalt-sound-server/actions/workflows/linux.yml)
![Linux x86-64 and ARM64](https://img.shields.io/badge/Linux-x86--64%20%7C%20ARM64-FCC624?logo=linux&logoColor=black)

`dewalt-sound-server` is a Swift 6 service that lets clients on a trusted local network control
a compatible DeWalt radio over HTTP. All clients share one Bluetooth Low Energy connection
managed by [DeWalt Sound Kit](https://github.com/vdkdamian/dewalt-sound-kit).

## Supported platforms

The server requires Swift 6.4 and pins Vapor to `5.0.0-beta.4` with optional package traits disabled.

- macOS 26.2 or later through CoreBluetooth.
- Linux x86-64 through BlueZ and its system D-Bus API.
- Linux ARM64 through BlueZ. Raspberry Pi Zero 2 W running 64-bit Raspberry Pi OS Lite is a
  deployment target pending hardware validation.

## Architecture

`RadioService` owns one `RadioBluetoothController` on the main actor. It tracks whether the server
should stay connected, handles release timeouts and publishes state changes to subscribers.

- `Application` configures Vapor, SwiftLog and the server lifecycle.
- HTTP routes decode requests, forward commands to `RadioService` and map errors to HTTP responses.
- `DeWaltSoundKit` handles discovery, authorization, credential storage, the radio protocol,
  serialized writes and automatic reconnection.

Bluetooth starts asynchronously, so `GET /health` works even when the adapter or radio is off.
During shutdown, the server cancels pending tasks, finishes event streams and disconnects the radio.

## Building

Check out `dewalt-sound-kit` alongside `dewalt-sound-server`. Swift Package Manager resolves the
kit from `../dewalt-sound-kit`. Use a revision that includes `RadioBluetoothController(autoReconnect:)`
and the disconnect race fix.

On Debian-based Linux systems, install and enable Bluetooth support first.

```bash
sudo apt update
sudo apt install bluez dbus
sudo systemctl enable --now bluetooth
```

From the server directory on macOS or Linux, build, run the tests and start the server.

```bash
swift package resolve
swift build
swift test
swift run dewalt-sound-server
```

The server binds to `127.0.0.1:8080` by default. For another LAN device to connect, explicitly use
`HOST=0.0.0.0` and strongly consider setting `API_TOKEN`.

The tests use `VaporTesting` and a mock `RadioServing` implementation. They run without a Bluetooth
adapter or physical radio.

## Minimal discovery and connection example

With the default configuration, open a second terminal and start discovery. Give the radio a
few seconds to appear, then repeat `GET /radios` if needed.

```bash
curl http://127.0.0.1:8080/health
curl -X POST http://127.0.0.1:8080/radios/discover
curl http://127.0.0.1:8080/radios
```

Replace the example UUID with the discovered radio's `id`.

```bash
curl http://127.0.0.1:8080/radio/connect \
  -H 'Content-Type: application/json' \
  -d '{"radioID":"00000000-0000-0000-0000-000000000000"}'
curl http://127.0.0.1:8080/radio/connection
```

If `state` is `authorizationCodeRequired`, replace `1234` with the four-digit code on the radio.

```bash
curl http://127.0.0.1:8080/radio/authorization \
  -H 'Content-Type: application/json' \
  -d '{"code":"1234"}'
```

Once connected, set the volume and check the radio state.

```bash
curl http://127.0.0.1:8080/radio/volume \
  -H 'Content-Type: application/json' \
  -d '{"volume":12}'
curl http://127.0.0.1:8080/radio
```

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
| `POST` | `/radio/volume/boost` | Set a volume until the song ends, see [Volume boost](#volume-boost) |
| `POST` | `/radio/power` | Set power with `{"isOn":true}` or `{"isOn":false}` |
| `POST` | `/radio/source` | Set `fm`, `dab`, `am`, `auxiliary`, `bluetooth`, or `off` |
| `POST` | `/radio/equalizer` | Set bass, middle, and treble, each 0–8 |
| `POST` | `/radio/fm/tune` | Tune using hundredths of MHz, e.g. `9870` |
| `POST` | `/radio/fm/scan` | Scan FM upward or downward |
| `POST` | `/radio/dab/scan` | Start a DAB scan |
| `POST` | `/radio/dab/stations/refresh` | Request the DAB station list |
| `POST` | `/radio/dab/station` | Select a DAB station index |
| `GET` | `/radio/events` | Reserved WebSocket endpoint; 501 on Vapor 5.0.0-beta.4 |

## Connection behavior

Use `POST /radio/release` to let another client connect directly over Bluetooth. The server
disables automatic reconnection before disconnecting. The timeout starts when the disconnect
completes.

```bash
# Release using RADIO_RELEASE_TIMEOUT, or indefinitely if it is unset.
curl -X POST http://127.0.0.1:8080/radio/release \
  -H 'Authorization: Bearer YOUR_TOKEN'

# Per-request release duration overrides RADIO_RELEASE_TIMEOUT.
curl -X POST http://127.0.0.1:8080/radio/release \
  -H 'Content-Type: application/json' \
  -H 'Authorization: Bearer YOUR_TOKEN' \
  -d '{"durationSeconds":300}'
```

Call `POST /radio/reconnect` to resume automatic reconnection to the previously authorized radio
before the timeout expires or after an indefinite release. The `unavailable` state means the
server is waiting for that radio.

While connected, the server asks the radio every 30 seconds whether it is on. `state` keeps the last known
values after the connection is lost, so use `state.isPoweredOn` only while `stateIsLive` is true.
`lastUpdated` tells when the radio last sent something, in seconds since 1970.

Overlapping commands can return `409 Conflict`. Retry after the current command completes.
If an iPhone cannot reach the server to request release, it may be unable to connect directly.

## Volume boost

`POST /radio/volume/boost` with `{"volume":25,"restoreAfterSeconds":120}` sets a volume and later returns to
the volume from before the boost. The Pi does this itself, so the phone does not have to stay awake.

- The volume returns when the current song ends, or earlier when the station feed reports a newer song or
  another station is selected. The feed is read every 15 seconds and can differ from what you hear.
- `restoreAfterSeconds` (1–3600) counts when the song or its length is unknown.
- A second boost starts over but still returns to the original volume.
- Another volume, set through the API or on the radio itself, ends the boost and stays.
- If the radio is off or out of reach at that moment, the volume returns once it is back.
- The boost is kept in memory. Restarting the server during a boost leaves the volume as it is.

## In-process events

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

Each in-process subscriber has a buffer for the latest 32 messages. Retained events arrive in
order. A slow subscriber can miss older events. The HTTP route currently has no WebSocket transport.

## Raspberry Pi OS Lite 64-bit deployment

For a new Pi Zero 2 W the [app installer](../dewalt-sound/README.md)
can perform the installation over SSH. Configure Wi-Fi, an admin user
and SSH password authentication in Imager. Boot the Pi and choose
**Wi-Fi → Install on Raspberry Pi** in the app. The wizard installs
the bundled ARM64 build, creates a private environment file, starts the
service and connects to the radio setup screen. The steps below describe
the manual alternative.

To refresh the server shipped in the app, run `deploy/build-pi-package.sh`
with Docker and sibling app and kit checkouts. The generated package
includes the Swift runtime, uses Debian system libraries and does not
require Swift or Docker on the Pi. The unit unsets HOSTNAME so Vapor
uses the configured HOST even when the OS supplies a hostname.

Build on an ARM64 Linux environment compatible with the target Pi OS release. Match the Pi's glibc
version or build against an older compatible userspace; an Ubuntu ARM64 build is not automatically
Raspberry Pi OS compatible. Also verify the produced ELF architecture, dynamic loader, linked
libraries, and Swift runtime availability:

```bash
swift build -c release --product dewalt-sound-server
file .build/release/dewalt-sound-server
ldd .build/release/dewalt-sound-server
readelf --version-info .build/release/dewalt-sound-server | grep GLIBC_
```

Use the Pi's `getconf GNU_LIBC_VERSION` to check the required glibc symbol versions. Avoid CPU flags
that target the build host if it is newer than the Pi's Cortex-A53. Check `ldd` again on the Pi and
provide any required Swift runtime libraries from a compatible toolchain.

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

The unit runs unprivileged, restarts after failures, sends SIGTERM for graceful shutdown, and creates a
mode-0700 state directory. Standard BlueZ system-bus policy
normally permits the required `org.bluez` calls. Do not install the example D-Bus policy unless a
hardened image denies the service user; if needed, review
`deploy/org.bluez.dewalt-sound.conf.example`, install a suitably restricted policy under
`/etc/dbus-1/system.d/`, and reload D-Bus. Root is not otherwise required at runtime.

### Memory observation

Use a release build for measurements and observe RSS over hours, including reconnect cycles and
slow network clients:

```bash
systemctl show dewalt-sound-server -p MemoryCurrent -p MemoryPeak
systemd-cgtop
journalctl -u dewalt-sound-server --since '10 minutes ago'
```

The design has no database, worker processes, polling loop, or unbounded application buffers. Those
choices reduce risk but are not a substitute for measurement on the 512 MB device.

## Known limitations

> [!NOTE]
> Track bugs separately in [GitHub Issues](https://github.com/vdkdamian/dewalt-sound-server/issues).

- `GET /radio/events` returns `501 Not Implemented` for authorized requests. Vapor's server-side
  WebSocket routes remain disabled through `5.0.0-beta.6`. That version also requires Swift Crypto 5,
  which conflicts with the kit's D-Bus dependency. Use `GET /radio` for a current snapshot.
- Raspberry Pi OS binary compatibility, Bluetooth behavior and graceful shutdown with a live radio
  still need hardware testing. Long-term memory use on the Pi Zero 2 W's 512 MB of RAM is unverified.
- Avahi discovery from iOS still needs testing on a local network.

## Continuous integration

The [Linux workflow](.github/workflows/linux.yml) builds and runs the hardware-independent tests
with the preinstalled Swift 6.4 toolchain on native x86-64 and ARM64 Ubuntu runners.

The workflow checks out the public `dewalt-sound-kit` repository alongside the server at a
pinned commit. No additional repository secrets or variables are required. To test a newer kit
revision, update the `ref` in the workflow's **Check out DeWalt Sound Kit** step.

To reproduce the build and test steps locally, use the same kit revision and run these commands
from the server directory.

```bash
swift build --build-tests
swift test --skip-build
```

## iOS app and Live Activities

Use the matching kit checkout containing `Playlist` and `NowPlaying`.
The iOS setup screen can export the environment file for a new Pi with
a random token. Install it privately as described above. Keep the environment
file and credentials out of version control.

The following routes require the configured bearer token.

| POST route | Body and result |
|---|---|
| /radio/session | Empty JSON object. Validates access and returns the same snapshot as GET /radio without changing the radio. |
| /radio/control | `{"operation":"selectDAB","preset":1}`. Operations are pair, retry, indoor, outdoor, saveFM, toggleDAB, removeDAB, selectFM and selectDAB. The last three require an existing preset. Returns a command response. |
| /radio/activity | `{"token":"<hex ActivityKit push token>","remove":false}`. Use true to unregister. Returns 503 unless both API_TOKEN and APNs credentials are configured. |

For background updates, enable Push Notifications for the iOS app and add
these variables to the existing environment file. Use an Apple APNs signing
key readable by the service user, e.g. a root-owned file with group
`dewalt-sound` and mode 0640 outside the home directory. Never send the
private key to the phone. Restart the service after changes.

```dotenv
APNS_KEY_PATH=/etc/dewalt-sound-apns.p8
APNS_KEY_ID=YOUR_KEY_ID
APNS_TEAM_ID=YOUR_TEAM_ID
APNS_ENVIRONMENT=sandbox
```

Use `production` for TestFlight and App Store builds. The topic uses the
app identifier `com.novem.DeWaltSound`. If you change it, also update the
topic in ActivityUpdates.swift. The Pi needs the correct time and outbound
HTTPS access to APNs and the broadcaster feeds. Keep the LAN endpoint private.
The server stores up to 16 ActivityKit tokens for up to eight hours, also across
a restart when the state directory is set. While subscribed, it checks the shared
radio every two seconds. A new song, station or volume is sent at high priority.
The battery level and a refresh every three minutes are sent at low priority, which
Apple may delay. An activity ends when the radio is turned off, released or set to a
source other than FM or DAB, and two minutes after the connection to the radio is lost.
If updates do not arrive, look for `Live Activity` in the service log:
`BadDeviceToken` usually means that `APNS_ENVIRONMENT` does not match the app build,
and `InvalidProviderToken` that the key, `APNS_KEY_ID` and `APNS_TEAM_ID` do not belong together.
The kit queries Nu op de Radio for Studio Brussel and recognized VRT stations,
and the feeds for Qmusic Belgium and Joe Belgium. It falls
back to the station when no current play can be verified.

## Remote access

A paired phone can control the radio away from home without a VPN or an open port. The Pi keeps
an outgoing WebSocket to a small [relay](relay), and the app sends its requests to the same relay.

| POST route | Body and result |
|---|---|
| /remote/pair | `{"relay":"https://…","name":"iPhone","publicKey":"<base64>"}`. Adds a phone and returns its identifier, the room and the server's public key. |
| /remote/status | Empty JSON object. Returns the paired phones and whether the relay is connected. |
| /remote/unpair | `{"device":"<identifier>"}`. Removes a phone and returns the new status. |

These routes need the API token and are not available through the relay, so pairing and removing
happen on the home network. They return 503 without `API_TOKEN` or
`DEWALT_SOUND_KIT_STATE_DIRECTORY`. The systemd unit sets the latter.

- **Encryption:** the phone and the Pi agree on a key with X25519 while pairing. Every request and
  answer is sealed with ChaCha20-Poly1305. The API token is never sent through the relay. There is
  no forward secrecy: whoever obtains a phone's stored key can read traffic recorded earlier.
- **Replay:** the Pi accepts each message once and only within 60 seconds. Phone and Pi need the
  correct time.
- **Scope:** only `/health`, `/radio…` and `/radios…` can be reached. MCP and pairing cannot.
- **Removal:** the Pi forgets the key immediately. After the last phone is removed, it also
  disconnects from the relay and uses a new room next time.
- **What the relay sees:** IP addresses, times, message sizes, a random phone identifier and
  whether the Pi is online. It can block or delay messages, but not read, change or invent them.

Pairing uses plain HTTP, like the rest of the local API. Someone who can already read the API
token on the home network can pair a device too. Check the list of devices in the app.

### Running the relay

The relay is a Cloudflare Worker with a Durable Object that sleeps between requests. It stores
nothing and works for any number of radios. From `relay`:

```sh
npm install
npm test
npx wrangler login
npm run deploy
```

Enter the printed `https://….workers.dev` address in the app under **Settings → Remote Access**.
Anyone who knows that address can use the relay for their own radio, but not reach yours.

## Diagnostics and radio control over MCP

The bridge runs the [official Swift SDK](https://github.com/modelcontextprotocol/swift-sdk)
inside the server process. Connect a Streamable HTTP client on the same trusted LAN:

```sh
codex mcp add dewalt-sound --url http://dewalt-sound.local:8080/mcp
```

Use the Pi's actual mDNS hostname and configured port. The stateless POST endpoint
rejects browser origins. Without a token it only offers the diagnostic tools below. Like
the public radio status API, these are readable by other machines on the LAN. Keep it
behind the LAN firewall.

- `radio_status` reports the current link state, Bluetooth availability, desired
  state, liveness and last known error category and signal level.
- `connection_history` returns the last 64 link transitions with UTC timestamps.
  Changes are recorded locally without a connected MCP client. Restarting clears
  history. An old D-Bus error alone does not establish a new disconnect.
- `wifi_status` reads wlan0 signal and packet counters where the driver exports
  them. Missing counters do not imply a failed connection.

If the endpoint is unreachable, compare the next history response with the
outage window. Continuous Bluetooth connectivity can help isolate a client or
LAN issue. No MCP request can reach the Pi while its network is offline.

### Radio control

Requests with the server's API token as a bearer token also get tools for every radio
function in the HTTP API: discovery, connecting, pairing, power, volume, source, equalizer,
FM, DAB and favorites. A wrong token gets a 401 response. Without a configured `API_TOKEN`
the control tools do not exist. Commands return once they are sent. Read `radio_state` for
the values confirmed by the radio.

The iOS installer generates the token. Read it on the Pi, then pass it to the client through
an environment variable. Traffic is plain HTTP, so use this on a trusted LAN only.

```sh
ssh -t <user>@dewalt-sound.local sudo grep API_TOKEN /etc/dewalt-sound-server
read -rs DEWALT_SOUND_TOKEN && export DEWALT_SOUND_TOKEN

codex mcp add dewalt-sound --url http://dewalt-sound.local:8080/mcp --bearer-token-env-var DEWALT_SOUND_TOKEN
claude mcp add --transport http dewalt-sound http://dewalt-sound.local:8080/mcp --header "Authorization: Bearer $DEWALT_SOUND_TOKEN"
```

Codex reads the variable whenever it starts. Claude Code saves the header in its own configuration.

## Raspberry Pi releases

The Raspberry Pi package workflow runs on pull requests and manual dispatch.
It checks out the pinned kit revision, runs ARM64 tests and uploads the
Bookworm build as an Actions artifact. Keep the kit revision in sync with Linux CI.
A stable tag (`1.2.3` or `v1.2.3`) also publishes `server-arm64.gz` and
`server.sha256` to GitHub Releases after both build and tests pass. Push the tag or publish
a release on github.com: an existing release gets the files added once the build is done.
Only the publish job has write access. Publishing a tag makes its executable
available for installation, so tag only reviewed commits.

For a standalone build, set `PI_OUTPUT_DIR` to an output directory when running
`deploy/build-pi-package.sh`. Without it the script updates the sibling app bundle.
