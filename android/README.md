# Spotflow Android BLE Gateway

A reusable Android library (Kotlin, shipped as an AAR) that turns any Android app into a **Spotflow BLE
gateway**: it connects to devices running the [Spotflow Device SDK](https://github.com/spotflow-io/device-sdk)
with the BLE transport enabled and relays their diagnostics (logs, metrics, core dumps, configuration) to
the Spotflow cloud over MQTT — **while the screen is off**, **across reconnects**, and **through network
outages**. It speaks version 1.1 of the Spotflow BLE protocol, **over-the-air (OTA) firmware updates**
included: it relays a device's update commands and results and downloads its firmware on its behalf (see
[OTA updates](#ota-updates)).

The goal is drop-in integration for hardware vendors who already ship an Android companion app (e.g. a
smart thermostat): add the library, hand it the connections the app already holds — or let its managed
layer scan and connect — and their BLE devices show up in Spotflow.

> **Download:** each [GitHub Release](https://github.com/spotflow-io/mobile-gateway/releases) (published automatically on every `v*` tag) attaches
> the demo **APK** (sideload to try the gateway) and the library, as a **Maven repository zip** (the way
> to add it to an app, see [Adding the library](#adding-the-library)) and as a bare `.aar`.

## Modules

| Module | Purpose |
| --- | --- |
| `spotflow-ble-gateway` | The reusable library (`io.spotflow.ble`), published as an AAR. |
| `app` | A reference gateway app that uses the library. |
| `react-native/` | npm packages: the gateway as a React Native module, and its `react-native-ble-manager` driver ([README](../react-native/README.md)). |

### Demo app

Open **Settings** (gear icon, top right), enter an ingest key, optionally size the buffer (RAM and flash,
in MB, shared by all devices), and tap **Save**; then tap **Start**. Settings can be changed while the
gateway runs: it keeps relaying with the old ones, and the main screen offers a **Restart** that applies
them within seconds (instead of a Stop/edit/Start round that leaves devices waiting). The app runs the
gateway in the foreground service and the main screen lists every device it relays — tap a name to
collapse or expand its details — with a status marker (green when relaying), its BLE and MQTT state,
messages waiting to upload, **Forwarded** (messages delivered to the cloud) and
**Received** (desired configuration received from the cloud, e.g. a log-severity change made in the
portal). While no device is listed it says what discovery is doing (scanning, waiting for Bluetooth,
retrying a failed scan). The header shows the app version, and a line under **Devices** shows the
gateway-wide buffer use against the limits in Settings (amber above 80%). The ingest key is stored
encrypted with the Android Keystore, and a gateway left running
resumes by itself after the app is updated or the phone reboots.

The demo runs a managed gateway that relays every Spotflow device in range. An app for real devices passes
a `DeviceFilter` that accepts only its own — see the security note under
[Managed gateway](#managed-gateway-the-library-finds-and-connects-devices).

## How it works

```mermaid
flowchart LR
    D["Spotflow device<br/>(BLE peripheral)"]

    subgraph G["Android gateway (library)"]
        direction TB
        subgraph BLE["BLE session · ends when the link drops"]
            direction TB
            S["LinkConnection<br/>over a BleLink: timed calls,<br/>ACK/NACK of OTA commands"]
            F["FrameCodec<br/>reassemble fragments"]
            A["ArtifactServer<br/>open · read · close"]
            S --> F
            F -- "artifact requests" --> A
            A -- "artifact responses" --> S
        end
        subgraph CL["CloudLink · one per device ID, outlives BLE sessions"]
            direction TB
            B[("StoreAndForwardBuffer<br/>RAM tier → flash tier<br/>(byte-bounded, FIFO)")]
            U["MqttUplink<br/>up to 16 publishes in flight<br/>session metadata re-sent on reconnect"]
            B --> U
        end
        K[("ArtifactCache<br/>firmware files,<br/>shared by all devices")]
        F -- "telemetry, reported config,<br/>OTA results" --> B
        A --> K
    end

    C["mqtt.spotflow.io:8883"]
    W["artifact URL<br/>(HTTPS)"]

    D -- "GATT read · capabilities,<br/>device ID, session metadata" --> S
    D -- "GATT notify · framed CBOR<br/>(TX Stream 0005)" --> S
    U -- "MQTTS · QoS 1<br/>user = device ID · pass = ingest key" --> C
    C -- "desired config (config-cbor-c2d)<br/>OTA commands (ota-cbor-c2d)" --> U
    U -- "desired config, OTA commands,<br/>held until a session can write them" --> S
    S -- "RX Stream 0006<br/>write no-response" --> D
    K -- "GET · Authorization: OtaSecret" --> W
```

Received BLE messages are reassembled and **buffered RAM-first** (spilling to a flash tier only once the
RAM tier is full, i.e. during longer outages), then a drainer publishes them to MQTT when the network is
available — so data survives outages, the flash isn't worn in steady state, and BLE ingestion never
blocks on the network.

The cloud side of each device (its buffer, MQTT connection and drainer — `CloudLink`) is independent of
the BLE connection: when a device disconnects, its link keeps uploading whatever is still buffered and
then closes; if the device reconnects meanwhile, the new session takes over the still-connected link.
Buffers left on disk by an earlier run are uploaded as soon as the gateway is created, even if those
devices never come back.

### Protocol

- **GATT** service `26530001-81E5-4861-82AE-2C92E6887922`, characteristics: Capabilities (`0002`),
  Device ID (`0003`), Session Metadata (`0004`), TX Stream `NOTIFY` (`0005`), RX Stream `WRITE`-no-response
  (`0006`).
- **Connection setup** — discover services and negotiate MTU, read Capabilities, Device ID and Session
  Metadata before enabling TX Stream notifications. Managed discovery reads the ID first so it can skip
  devices it won't relay. Some devices stop answering reads once their TX stream is running.
- **Link parameters** — if a device requests a supervision timeout shorter than 2 s (seen: 420 ms, which
  drops the link on any brief radio gap), the gateway asks Android for balanced connection priority, which
  renegotiates a 5 s timeout. Managed mode only.
- **Framing** — a message may exceed the negotiated ATT MTU (as low as 23 bytes), so it is split into
  fragments. `FrameCodec` handles fragmentation (outgoing) and reassembly (incoming). Flags: `IS_FIRST`
  (`0x01`), `IS_LAST` (`0x02`), `NEEDS_ACK` (`0x04`, protocol 1.1: the receiver answers with an
  `ACK`/`NACK` control frame; the gateway sets it on OTA commands, and drops a message whose fragments
  disagree on it). The other bits are reserved and ignored.
- **Protocol version** — the gateway speaks protocol 1.1 and works with 1.0 devices. Capabilities holds
  the major and minor version and, from 1.1, a feature byte whose bit 0 says the device takes OTA updates
  through the gateway. Such a device gets them (see [OTA updates](#ota-updates)); any other is relayed
  for telemetry and configuration only.
- **Encryption** — a device can require an encrypted (paired) link for everything but Capabilities; the
  Device SDK does by default when built with OTA. Pair (bond) such a device with the phone, or the
  session fails with a `PAIRING_REQUIRED` error (its `gattStatus` says what the device answered).
- **Message types** — `TELEMETRY` (`0x02`), `REPORTED_CONFIGURATION` (`0x03`),
  `DESIRED_CONFIGURATION` (`0x04`). Telemetry payloads carry logs, metrics **and core-dump chunks**; the
  gateway relays them opaquely (CBOR is not parsed). OTA uses `OTA_D2C` (`0x05`, results), `OTA_C2D`
  (`0x06`, commands), `ARTIFACT_REQUEST` (`0x07`) and `ARTIFACT_RESPONSE` (`0x08`), and the unfragmented
  `ACK`/`NACK` control frames (`0x00`/`0x01`) with which the device answers OTA commands. Anything a
  device sends that is not its to send (or an OTA message from a device without OTA) is dropped.
- **Cloud** — one MQTT-over-TLS connection per device to `mqtt.spotflow.io:8883`, QoS 1, with MQTT
  `username = device ID` and `password = ingest key`. TLS is validated by the Android system trust store
  (Let's Encrypt ISRG Root X1 — no bundled CA). Telemetry and session metadata publish to `ingest-cbor`,
  reported configuration to `config-cbor-d2c`, OTA results to `ota-cbor-d2c`; desired configuration
  (e.g. the minimal log severity set in the portal) is received from `config-cbor-c2d` and written down
  the RX Stream, in order, and acknowledged to the broker only once written. OTA commands arrive on
  `ota-cbor-c2d`, subscribed to only for devices that take OTA updates.
- **Session metadata** is read from the device at the start of every BLE session and published ahead of
  its telemetry. The cloud applies it per MQTT connection, so after a reconnect the gateway publishes the
  one in effect again before anything else.
- **Desired configuration details** — the broker publishes it on a per-device topic *below* the
  subscribed one (`config-cbor-c2d/<workspace>/<device>`), so, like the Device SDK, the gateway matches
  the topic by prefix. It is written only after the device has sent its reported configuration in the
  current session: the Device SDK discards desired configuration that arrives earlier. Until then it
  stays queued and unacknowledged, so nothing is lost while the device is away. A failed write is
  retried; after three failures in a row the configuration waits, still unacknowledged, for the next
  session. What the broker resends after a reconnect is matched to what is queued, so it is written once.
- **Desired configuration after a device reboot** — the broker sends desired configuration only when an
  MQTT connection is established (a device on MQTT directly gets it again on every reboot). Because the
  gateway keeps a device's MQTT connection across BLE reconnects, it remembers the last configuration
  written to the device and writes it again at the start of each session, unless newer configuration is
  pending — so a rebooted device, which starts from its compiled defaults, is brought back in sync.
- **Upload** — up to 16 messages are in flight at once, sent in order, so throughput is not bound to one
  network round trip per message.
- **Delivery** is at-least-once: when a connection is lost, the messages still waiting for their
  acknowledgement may or may not have reached the broker, and are sent again — so they can arrive twice.
- **Reassembly** only delivers a message whose size matches the length declared in its first fragment;
  a message with a lost fragment is dropped rather than forwarded truncated.

### OTA updates

Protocol 1.1 lets a device take firmware updates through its gateway, and this one relays them for every
device whose Capabilities advertise OTA (turn that off with `GatewayOptions { otaEnabled = false }`). The
update is deployed in the Spotflow portal as for any other device; the gateway carries three things:

- **Commands** — the gateway subscribes to the device's OTA commands (`ota-cbor-c2d`) once its session
  metadata is published, the order the Device SDK follows on MQTT, and subscribes again on every new MQTT
  connection and every BLE session: the cloud resends an unfinished update on each subscription, which is
  how a rebooted device picks it up again. Each command is written down the RX Stream as `OTA_C2D` with
  `NEEDS_ACK`, one at a time. The device answers `ACK` or `NACK`; a `NACK`, or no answer within 5 s,
  retransmits the same message (same sequence number) after a backoff growing from 1 to 30 s. A command is
  acknowledged to the broker only once the device has acknowledged it; one the device did not get waits,
  unacknowledged, for its next session. Commands are forwarded unchanged: the gateway does not parse the
  manifest.
- **Results** — the device's `OTA_D2C` messages are published to `ota-cbor-d2c`, through the same
  store-and-forward buffer as telemetry.
- **Firmware** — the device fetches the artifact through the gateway in blocks (`ARTIFACT_REQUEST`: open,
  read, close; answered with `ARTIFACT_RESPONSE`). On open, the gateway downloads the whole artifact over
  HTTPS from the URL in the request, with `Authorization: OtaSecret <secret>`, into the app's cache
  directory, and answers every read from that file — so a transfer reopened after a timeout or a
  reconnect gets exactly the same bytes, as the protocol requires.
  - One download per artifact, shared by every device updating to it. It carries on when the device gives
    up waiting (the Device SDK repeats a request every 2 s for up to 120 s, then opens a new transfer and
    resumes from where it was) or disconnects; the device's next open finds it done.
  - HTTPS only. Redirects are followed, but the secret goes only to the URL's own host. A download cut
    off midway resumes with an HTTP range request.
  - An artifact over `GatewayOptions.otaMaxArtifactBytes` (32 MiB by default, the Web App gateway's limit) is
    refused as too large. Download failures are reported to the device as "access denied" (HTTP 401, 403,
    404) or "transient failure" (network, HTTP 5xx), which the Device SDK retries with backoff.
  - Up to four artifacts are kept, the least recently opened dropped first. They are deleted when the
    gateway shuts down, and anything left by an earlier run before the first download.
  - URLs and secrets never appear in logs.

`DeviceReport.otaEnabled` says whether a device takes updates through the gateway, and
`activeFirmwareTransfer` shows the current transfer, or null if none is tracked. While the artifact is
being prepared, `sizeBytes` is null. `lastReadEndOffsetBytes` is the end offset of the latest block the
gateway prepared for a device read, not proof of receipt or installation. The transfer state clears
when the transfer closes or the BLE session ends; it does not report update success.

The gateway handles the download credentials and decides which bytes reach the device, but it does not
vouch for the firmware: that is checked on the device (its update handler and bootloader verify the
image). The Device SDK requires an encrypted link when built with OTA, so pair such a device with the
phone (see **Encryption** above).

### Package layout (`spotflow-ble-gateway/src/main/java/io/spotflow/ble`)

The library is built in Kotlin's explicit-API mode: what is public is public on purpose, and
`spotflow-ble-gateway/api/spotflow-ble-gateway.api` records it (CI fails if the two disagree). Everything
else is internal.

- **Public** — `SpotflowGateway`, `GattBridge`, `BleLink` / `NotificationListener` /
  `GattRef` / `BleLinkException`, `Attachment` / `AttachmentState` / `AttachmentEnd`, `DeviceError`,
  `GatewayOptions`, `SpotflowLog` / `SpotflowLogger`; `cloud/` `CloudEndpoint`, `CredentialsProvider` +
  `StaticIngestKey`; `diagnostics/` `GatewayReport`, `DeviceReport`, `BufferUsage`, `FirmwareTransfer`;
  `protocol/GattProfile` (UUIDs, advertisement matching, device ID reads); `managed/` `ManagedGateway`,
  `DeviceFilter`, `ScanStatus` / `ScanState`, `SpotflowGatewayService`.
- `protocol/` — `MessageType`, `Message`, `FrameCodec`, `DeviceCapabilities`, `ArtifactProtocol` (pure
  JVM, unit-tested).
- `transport/` — `LinkConnection` (the protocol core over any `BleLink`: framing, ACK/NACK, timing
  every call), behind the `BleConnection` interface; `GattClient` (the native `BleLink` adapter: a
  `BluetoothGatt`'s callbacks and serialized operation queue, behind `GattBridge`).
- `cloud/` — `MqttUplink` (behind the `Uplink` interface), `StoreAndForwardBuffer` (a device's two-tier
  RAM+flash queue) within `BufferPool` (the gateway-wide RAM and flash budget), backed by `MessageStore`
  (the shared SQLite flash tier).
- `ota/` — `ArtifactServer` (a BLE session's artifact transfers), `ArtifactCache` (the gateway's
  downloaded artifacts), `HttpArtifactDownloader` (behind the `ArtifactDownloader` interface).
- `GatewaySession` (BLE side), `CloudLink` / `CloudLinkRegistry` (per-device cloud side that outlives BLE
  sessions) — orchestration. `GatewayPlatform` is the seam between that logic and Android (adapter,
  connectivity, MQTT client), which is what lets it be unit-tested.
- `managed/` — the managed gateway, a layer on top of the relay: `ManagedGateway`
  (discovery and the per-device reconnect loop), `ManagedGattCallback` (the GATT callback it registers:
  prepares the link, forwards events to `GattBridge`, guards the supervision timeout), `SpotflowScanner`,
  `ManagedPlatform` (its own seam to Android), `SpotflowGatewayService`.

## Adding the library

The library needs an app on **Kotlin 2.1 or newer**, with `minSdk` 26 and `compileSdk` 35 or newer.

The library is not on Maven Central yet. Each release attaches
`spotflow-ble-gateway-<tag>-maven.zip`: a Maven repository holding the AAR **and its POM**, so Gradle
resolves the library's own dependencies (the MQTT client, coroutines, AndroidX core). Unzip it into your
project — say `spotflow-maven/` — and point Gradle at it:

```kotlin
// settings.gradle.kts
dependencyResolutionManagement {
    repositories {
        google()
        mavenCentral()
        maven { url = uri("$rootDir/spotflow-maven") }
    }
}

// app/build.gradle.kts
dependencies {
    implementation("io.spotflow:spotflow-ble-gateway:<version>")
}
```

If you take the bare `.aar` instead (`implementation(files("libs/….aar"))`), it comes with no dependency
information; add what it needs yourself, or the app crashes with `NoClassDefFoundError` at runtime:

```kotlin
implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.11.0")
implementation("androidx.core:core-ktx:1.16.0")
implementation("com.hivemq:hivemq-mqtt-client:1.4.2")
```

Either way, the MQTT client pulls in several Netty jars that ship colliding `META-INF` entries, which
fails the build ("2 files found with path…") until they are excluded:

```kotlin
android {
    packaging {
        resources {
            excludes += setOf(
                "META-INF/INDEX.LIST", "META-INF/DEPENDENCIES",
                "META-INF/LICENSE", "META-INF/LICENSE.txt", "META-INF/NOTICE", "META-INF/NOTICE.txt",
            )
            pickFirsts += setOf("META-INF/io.netty.versions.properties", "META-INF/native-image/**")
        }
    }
}
```

R8 / ProGuard rules come with the library (CI builds the demo shrunk by R8 to check them). Coming from
0.1.x? See the migration notes in [CHANGELOG.md](../CHANGELOG.md).

## Quick start

The library has two layers:

- **`SpotflowGateway`** (`io.spotflow.ble`) — the core, for apps that hold their own BLE connections to
  their devices. The app attaches each connection; the gateway speaks the Spotflow protocol over it and
  relays the device to the cloud. The app decides which devices to relay and reconnects them.
- **`ManagedGateway`** (`io.spotflow.ble.managed`) — a standalone gateway: it scans for Spotflow
  advertisements, connects to read each candidate's device ID, and relays and reconnects only the devices
  its `DeviceFilter` accepts. For apps with no BLE connection of their own, like the demo.

Create one gateway per process.

### Attaching a link (any BLE library)

For apps whose BLE library keeps the `BluetoothGatt` to itself (e.g. a React Native app on
`react-native-ble-manager` or `react-native-ble-plx`): implement `BleLink` over the library — reads, writes
without response, enabling and disabling notifications, and the disconnect — and attach it. The gateway
keeps the Spotflow protocol and the cloud side; the host keeps permissions, discovery, connecting, MTU
negotiation, reconnecting and its operation queue. React Native apps on `react-native-ble-manager` can use
the [React Native packages](../react-native/README.md) instead of writing the link.

Use `GattProfile.SERVICE` as the UUID in your BLE library's scan filter. If you already scan broadly,
`GattProfile.advertisesService(scanResult)` checks whether an Android scan result lists the UUID. A
missing UUID in the advertisement doesn't rule out a service on the connected device. The Spotflow
device ID is read over GATT, not from the advertisement.

```kotlin
val gateway = SpotflowGateway(context, StaticIngestKey("<ingest-key>"))
// Optional: select by ID while connected, before starting a relay.
if (GattProfile.readDeviceId(myLink) in myProvisionedDevices) {
    val attachment = gateway.attach(myLink)
    // Observe attachment.state for Starting, Ready(deviceId), or Ended(result).
    // Later, to stop relaying without disconnecting:
    attachment.detach()             // returns immediately
    val end = attachment.awaitEnd() // wait for the result after best-effort cleanup
}
```

- **Device-provisioned ingest keys:** use `SpotflowGateway.usingDeviceIngestKeys(context)` instead of
  supplying credentials. The gateway reads the optional Ingest Key characteristic on each attachment
  and reports `DEVICE_INGEST_KEY` if it cannot obtain a valid key. There is no fallback between the
  two modes. After a process restart, device-key data on flash waits for the same device ID, key and
  broker endpoint. React Native uses device keys by default.
- **One link is one connected, service-discovered connection.** When it drops, the attachment ends
  (`DISCONNECTED`); attach a fresh link after reconnecting. Every attachment ends exactly once, and
  `awaitEnd()` says why: `DETACHED`, `REPLACED` (the same address was attached again),
  `DISCONNECTED` or `FAILED` (with the `DeviceError`, e.g. `PAIRING_REQUIRED` for a device that needs
  an encrypted link, or `DUPLICATE_DEVICE` for another peripheral reporting a device ID already
  relayed; `gattStatus` holds the Bluetooth stack's status where there was one).
- **Cleanup is best effort.** Before `awaitEnd()` returns, the gateway waits up to 2 s for TX notifications
  to be disabled. A pending operation may still finish later; the gateway does not disconnect the link.
  Only the attachment handle stops a host-owned session. To stop the entire gateway, call `shutdown()`:
  it returns immediately, releases resources and hands off buffered data to flash in the background,
  and does not accept any new attachments.
- **The adapter's contract** is on `BleLink`. In short: queue calls per connection, together with the
  host's own operations, and run them one at a time in the order they were issued — the gateway waits for
  one call at a time, but may issue the next while one it stopped waiting for still runs; settle every
  call, also those the gateway stopped waiting for; `writeWithoutResponse` returns once the
  last value is on its way, not merely queued; `enableNotifications` and `disableNotifications` return
  once the CCCD write has completed; `maxWritePayloadBytes` is the ATT MTU minus 3 (20 if unknown); report
  failures as `BleLinkException` with the GATT status where there is one.
- **Timing.** Every call is timed from when it is issued, including any time behind the host's own
  operations: 10 s for a read or a change to notifications, 10 s plus 100 ms per frame for a write. A call
  that runs out ends the attachment `FAILED`. Negotiate a larger MTU before attaching.
- **Device checks.** `GattProfile.readDeviceId(link)` reads only the ID and does not start relaying. With
  `attach(link)` the gateway reads it again during setup. An ID allowlist is not authentication: protect
  the link with encryption and restrict pairing. Managed discovery relays under the exact ID it checked.

### Attaching a `BluetoothGatt`

For apps that hold a `BluetoothGatt` themselves, `GattBridge` supplies the `BleLink` for the same
`gateway.attach` call. Use one bridge per `BluetoothGatt`:

```kotlin
val bridge = GattBridge(myCallback)   // your own BluetoothGattCallback receives every event
val gatt = device.connectGatt(context, false, bridge.callback, BluetoothDevice.TRANSPORT_LE)

// In your setup flow (myCallback), after connection, service discovery and any MTU exchange have finished:
val attachment = gateway.attach(bridge.link(gatt))
```

**Host contract:**
1. Either register `bridge.callback` and pass your own callback as the bridge's delegate, as above: it
   gets every event once the bridge has seen it, as Android would have delivered it — the gateway's own
   too (notifications and results on the Spotflow characteristics), which it can ignore. Or register
   your own callback and forward connection and MTU changes, characteristic reads/writes/
   notifications, and descriptor writes to `bridge.callback`; forward both the API 33+ and older
   overloads of `onCharacteristicRead` and `onCharacteristicChanged`.
2. Run your own GATT operations inside `bridge.runExclusive { gatt -> ... }` while attached — the
   Android BLE stack allows only one outstanding GATT operation at a time, and this serializes yours with
   the gateway's. (As a second line of defence the gateway ignores results for characteristics it did not
   ask about.) Keep the blocks short: a gateway operation has 10 s, counted from when it is issued, so
   also while it waits for your block; one that runs out ends the session. Reading diagnostics does
   not trigger GATT operations. If the app needs signal strength, it can read it through its own stack.
3. The host owns setup and reconnection. After reconnecting and preparing the same GATT, attach a fresh
   `bridge.link(gatt)`; its callback stays valid. If the bridge missed the MTU exchange, pass the known
   `mtu` to `link`; otherwise it falls back to 20-byte writes when it has not seen an MTU.

### Managed gateway (the library finds and connects devices)

```kotlin
val managed = ManagedGateway(
    context,
    StaticIngestKey("<ingest-key>"),
    deviceFilter = { address, deviceId -> deviceId in myProvisionedDevices },
)
managed.startScanning() // scans for the Spotflow service, connects, relays, reconnects
managed.diagnosticsSnapshot() // device and buffer report; observe scanStatus separately
```

> **Security — the `deviceFilter` is required for a reason.** The managed gateway connects to anything
> that advertises the Spotflow service, and the BLE protocol does not authenticate devices. A filter that
> accepts everything (`DeviceFilter.AcceptAll`, fine for a demo or a lab) lets any nearby peripheral
> publish data under any device ID in your workspace, using your ingest key, and receive that device's
> desired configuration. The gateway also refuses a second live session for a device ID that is already
> connected, and never relays a device with an empty ID.

A device the filter rejects is disconnected without attaching. It can be picked up again after ten
minutes or on the next advertisement after `managed.retry()` — for example, after provisioning a new ID.
`managed.ignoreDevice(address)` stops a managed device and excludes it from discovery until you call
`managed.allowDevice(address)`; `retry()` never clears an explicit exclusion.

The app can also call `managed.attach(link)` to relay a host-owned connection. This bypasses the managed
filter: the app selects the device and controls its attachment. The scan leaves the device alone while
the host is relaying it, and may pick it up again afterwards if it isn't ignored.

### Background operation (screen off)

Run a managed gateway from the bundled foreground service:

```kotlin
SpotflowGatewayService.gatewayFactory = { ctx -> ManagedGateway(ctx, StaticIngestKey(key), deviceFilter) }
SpotflowGatewayService.onReady = { it.startScanning() }
SpotflowGatewayService.start(context)
```

To apply new settings, update the hooks and call `SpotflowGatewayService.restart(context)`: it replaces
the gateway in place while the service stays in the foreground, so relaying pauses only while devices
reconnect. Data the old gateway held is written to flash and delivered by the new one — also for devices
that don't reconnect.

`SpotflowGatewayService.gatewayFlow` is a `StateFlow` of the gateway the service hosts (null while it
isn't running); collect it to follow the gateway across restarts.

It runs as foreground service type `connectedDevice` with a persistent (customizable) notification; the
app declares the permissions for it (see [Permissions and manifest](#permissions-and-manifest)). For a
dedicated always-on gateway, also guide users to disable battery optimization (Doze) for the app.

The service is `START_STICKY`, so Android recreates it after killing the process — but in a fresh process
the static `gatewayFactory` / `onReady` hooks are unset. **Set them from `Application.onCreate()`**
whenever the gateway should be running (the demo's `GatewayApp` does this from a persisted flag);
otherwise the restarted service stops itself and relaying ends until the app is opened again.

An app that attaches its own connections keeps them alive in a foreground service of its own, and holds
its `SpotflowGateway` there.

### Observing the gateway

```kotlin
attachment.state                     // StateFlow<AttachmentState>: lifecycle of this attachment
val report = gateway.diagnosticsSnapshot() // Same method on ManagedGateway
report.devices                       // BLE and cloud state, counters, errors, OTA progress
report.bufferUsage                   // RAM and flash usage, limits, and flash availability
managed.scanStatus                   // StateFlow<ScanStatus>: what discovery is doing
```

- An attachment starts in `Starting`, becomes `Ready(deviceId)` when it can receive and buffer BLE
  messages, and finishes in `Ended(result)` after cleanup. `Ready` doesn't imply an MQTT connection.
  `awaitEnd()` returns the same result without requiring a state collector. The host decides when to
  reattach; managed mode retries.
- Diagnostics are built from in-memory counters on request; no BLE, network, or disk I/O is performed.
  The demo takes a snapshot immediately and about once per second while visible. A device row shows the
  latest attachment's state and, while its cloud connection isn't working, why (`cloudError`:
  `CLOUD_UNREACHABLE` or `AUTH_REJECTED`, both retried); uploads may continue after the attachment ends.
  `detach()` drops the row. A device that disconnected or failed keeps its row until it is attached
  again; of those, the report keeps the 64 that ended last.
- `ScanStatus.state` says whether discovery is running — `SCANNING`, `WAITING_FOR_BLUETOOTH`, `RETRYING`
  (with `error`, e.g. a missing permission) or `STOPPED`.
- `bufferUsage.flashAvailable` is false if the persistent buffer could not be opened; `flashMaxBytes = 0`
  separately indicates flash buffering was disabled in the options. Phone connectivity is monitored
  internally; apps can observe Android connectivity separately if needed for their UI.
- `otaEnabled` and `activeFirmwareTransfer` show whether a device supports OTA through the gateway and
  the current firmware transfer (see [OTA updates](#ota-updates)).
- The library logs to logcat at `INFO` and above, and its lines can contain device IDs. Route them
  elsewhere, raise the threshold or silence them through `SpotflowLog.logger` / `SpotflowLog.minPriority`.

## Resilience

```mermaid
flowchart TD
    A["BLE message received"] --> B["reassemble → append to the device's queue in RAM"]
    B --> R{"RAM budget<br/>exceeded?"}
    R -- "yes" --> S["spill the oldest to flash, one batch<br/>(flash full too: the device holding<br/>the most loses its oldest)"]
    Q(["queued, oldest first:<br/>flash, then RAM"])
    R -- "no" --> Q
    S --> Q
    Q --> C{"network up and<br/>MQTT connected?"}
    C -- "no" --> W["wait for the network,<br/>reconnect with backoff,<br/>re-send the session metadata in effect"]
    W --> C
    C -- "yes" --> P["publish up to 16 at once (QoS 1)"]
    P --> K{"acknowledged<br/>by the broker?"}
    K -- "yes" --> X["remove from the buffer"]
    K -- "no" --> F["keep it and retry, one at a time<br/>(dropped only if the broker keeps<br/>refusing that very message)"]
    F --> C
```

- **Reconnect** (managed gateway) — a dropped BLE link is reconnected automatically: right after a
  working session drops, with a direct connect (about a second when the device is still in range); if
  that fails, with `autoConnect` so Android re-attaches the moment the device reappears, with exponential
  backoff. A device that stays away for 10 minutes is released (freeing one of Android's limited GATT
  client slots) and picked up again by the scanner when it reappears.
- **Discovery** (managed gateway) — the scan runs for the life of the gateway, so it is frugal:
  `BALANCED` for the first two minutes, to find what is in range quickly, then low-power (known devices
  reconnect through `autoConnect`, so the scan only has to notice new ones). It is restarted every 25
  minutes, inside the 30 minutes after which Android throttles a scan, and a scan that fails — which
  Android reports once and never again — is retried with backoff rather than leaving discovery dead until
  Bluetooth is toggled.
- **Network** — the gateway watches the phone's connectivity: with no network, uploads wait for one
  instead of retrying, and they resume the moment it is back rather than at the end of a backoff. A
  connection that drops is noticed as it happens — also during a quiet period — and re-established, and
  the device's session metadata is published on it first, since the cloud applies it per connection.
- **Store-and-forward buffer** — a two-tier buffer keeps diagnostics flowing through outages without
  wearing the flash. In steady state messages flow through a small **RAM tier only** (no disk writes);
  once the RAM tier fills (`ramBufferBytes`, default 1 MiB — i.e. the network has been down a while) the
  oldest messages **spill to a crash-safe, byte-bounded SQLite tier** that survives the app being killed
  or the phone rebooting. Flash is written, read and cleared in batches (one transaction each), so an
  outage costs occasional flash writes rather than several per message. The flash tier is bounded by
  `flashBufferBytes` (default 49 MiB), and everything drains in FIFO order once connectivity returns —
  whether or not the device is still connected. With `flashBufferBytes = 0` there is no flash tier at
  all (RAM-only). Trade-off: data still in the RAM tier is lost if the process is killed.
  Sizes count each message's payload plus an estimate of the overhead of holding it, so the limits track
  real use even when messages are tiny.
- **Shared budget, fair eviction** — both limits apply to the **whole gateway**, however many devices it
  relays, so its footprint is predictable. Each device still has its own queue (it uploads over its own
  MQTT connection, in its own order, and one device's outage never blocks another's uploads), but all
  queues draw on the same budget: when RAM is full, the device holding the most RAM spills first; when
  flash is full, the device holding the most flash loses its oldest messages first. A device that floods
  the buffer or stays offline for long therefore gives up its own data before anyone else's. All devices
  share one database (`spotflow_buffer.db`); buffers in the per-device files of versions before 0.1.8 are
  moved into it on first start.
- **Storage trouble** — the database is opened in the background, never on the thread that creates the
  gateway. If it cannot be opened (storage full or failing), the gateway keeps relaying with the RAM tier
  only and says so in `BufferUsage.flashAvailable`.
- **Bluetooth off/on** — the gateway watches the Bluetooth adapter itself, so turning Bluetooth off ends
  every session as `DISCONNECTED` even when no GATT disconnect callback arrives (it often doesn't), which
  would otherwise leave a session parked forever. The managed gateway also stops discovery and reconnects
  its devices once Bluetooth is back — even with the screen off, since it runs in the foreground service.
  The demo app additionally prompts to enable Bluetooth before starting and shows a tappable banner if
  it's turned off while running.
- **Cloud errors** — a rejected ingest key surfaces as `DeviceError.Kind.AUTH_REJECTED` with the broker's
  CONNACK reason (e.g. `BAD_USER_NAME_OR_PASSWORD`), and ends the session. Instead of hammering the broker,
  the managed gateway asks the `CredentialsProvider` again after a pause that grows from one to fifteen
  minutes — so a rotated or corrected key is picked up — or at once on `managed.retry()`. Background
  uploads also retry rejected credentials automatically, even if the device never reconnects; the
  device's `cloudError` says `AUTH_REJECTED` meanwhile.
- **Poison messages** — a message the broker keeps refusing is dropped after 5 refusals; one the broker
  answers by hanging up, or never acknowledges, after 10 — so it can't block the rest of the buffer. This
  is judged only while that message is the only one in flight, so a bad message never takes its
  neighbours with it. A connection lost to the network, or a broker that refuses because the workspace is
  over its quota, never counts against a message.
- **Slow and dead uplinks** — an uplink counts as stalled when nothing at all is acknowledged for 20 s,
  not when one message takes long: a slow link working through a window of core-dump chunks is left
  alone, a dead one is reconnected.

## Configuration

```kotlin
val gateway = SpotflowGateway(
    context,
    StaticIngestKey(key),          // or implement CredentialsProvider for rotation / per-device keys
    GatewayOptions {
        endpoint = CloudEndpoint("mqtt.staging.example.com")   // default: Spotflow production
        ramBufferBytes = 1L * 1024 * 1024     // RAM tier, all devices; spills to flash only past this
        flashBufferBytes = 49L * 1024 * 1024  // flash tier, all devices; 0 for RAM only
        otaEnabled = true                     // relay OTA updates of devices that support them
        otaMaxArtifactBytes = 32L * 1024 * 1024
    },
)
```

Every option is optional; `GatewayOptions.DEFAULT` holds the defaults shown above (with the production
endpoint), and `options.copy { … }` derives a variant. `ManagedGateway` takes the same options after
its `DeviceFilter`.

The library is **Kotlin-first**: what a host implements — `BleLink`, `CredentialsProvider`,
`DeviceFilter` — and `Attachment.awaitEnd()`, `GattBridge.runExclusive` and `GattProfile.readDeviceId`
are suspending functions, so an app written in Java needs a Kotlin layer of its own to use them. The rest
can be called from Java directly: `new GatewayOptions.Builder()`, the constructors, `StaticIngestKey`,
`DeviceFilter.AcceptAll` and the `GattProfile` UUIDs.

The connection to the broker is always TLS and publishes with QoS 1, to the platform's topics.
`CredentialsProvider` is a functional interface, called on every connection attempt, so hosts can resolve
the ingest key per device or refresh it on demand.

## Permissions and manifest

The library declares only what it needs in every mode: `INTERNET` and `ACCESS_NETWORK_STATE`, plus the
(unexported) `SpotflowGatewayService`. What else an app needs depends on how it uses the library, so the
app declares it in its own manifest, where nothing of the library's can change it:

- **Attaching its own connections** (`attach`, `GattBridge`): nothing more than its BLE stack already
  needs.
- **Managed gateway** (`ManagedGateway` scans and connects):

  ```xml
  <uses-permission android:name="android.permission.BLUETOOTH_SCAN"
      android:usesPermissionFlags="neverForLocation" tools:targetApi="s" />
  <uses-permission android:name="android.permission.BLUETOOTH_CONNECT" />
  <uses-permission android:name="android.permission.BLUETOOTH" android:maxSdkVersion="30" />
  <uses-permission android:name="android.permission.BLUETOOTH_ADMIN" android:maxSdkVersion="30" />
  <uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" android:maxSdkVersion="30" />
  ```

  Drop `neverForLocation` if the app derives location from BLE scans, and the `maxSdkVersion` if it uses
  location on newer versions too.
- **Running it in `SpotflowGatewayService`**, additionally:

  ```xml
  <uses-permission android:name="android.permission.FOREGROUND_SERVICE" />
  <uses-permission android:name="android.permission.FOREGROUND_SERVICE_CONNECTED_DEVICE" />
  <uses-permission android:name="android.permission.POST_NOTIFICATIONS" />
  ```

  Without them Android refuses to bring the service to the foreground, and it stops itself.

Runtime notes:

- **Android 12+ (API 31+):** the app requests `BLUETOOTH_SCAN` + `BLUETOOTH_CONNECT` at runtime;
  `POST_NOTIFICATIONS` on Android 13+.
- **Android 11 and older (API ≤ 30):** BLE scanning requires the **Location** permission **and** the
  system Location toggle to be **on** — otherwise scanning silently finds nothing.
- **Bluetooth LE is declared as used, not required**, so the library does not narrow the devices your app
  is offered to on Google Play. If the app is useless without BLE, declare
  `<uses-feature android:name="android.hardware.bluetooth_le" android:required="true" />` yourself.

## Building

Requires **JDK 17** and the **Android SDK** (the library compiles against API 35, the demo against 36;
`minSdk 26`). The Gradle project is this directory, `android/`: run the commands below from it. Point Gradle
at the SDK via a `local.properties` with `sdk.dir=/path/to/Android/sdk` (or the `ANDROID_HOME` env var).

```bash
./gradlew :spotflow-ble-gateway:testDebugUnitTest   # run the library unit tests (no device needed)
./gradlew :app:testDebugUnitTest                    # run the demo's screen tests (no device needed)
./gradlew :spotflow-ble-gateway:assembleRelease     # build the AAR
./gradlew :app:assembleDebug                        # build the demo app
./gradlew :spotflow-ble-gateway:apiDump             # after changing the public API on purpose; commit the result
```

CI (`.github/workflows/ci.yml`) runs the library's and the demo's unit tests, the public-API check and
lint, builds the release AAR and the demo shrunk by R8 (which checks the library's ProGuard rules), and
builds the demo APK — on every push to `main` and every pull request. Dependabot proposes dependency
updates; a few are held back on purpose, each with its reason in `.github/dependabot.yml` and
`gradle/libs.versions.toml`.

**Releasing:** set `spotflowVersion` in `android/gradle.properties` (the one version of the library and the demo;
the demo's version code is derived from it), commit, and tag that commit `v<version>`. The tag runs
`.github/workflows/release.yml`, which refuses to continue if the tag and `spotflowVersion` disagree, then
tests and publishes the AAR, its Maven repository and both npm tarballs as a GitHub Release,
and stages the npm packages for maintainer approval. A separate job adds the signed demo APK if signing
is configured. Pull requests can also get staged npm alphas; see
[Publishing](../react-native/README.md#publishing).

### Signing

The demo's signing key is never committed. Gradle reads it from `SPOTFLOW_KEYSTORE_FILE`,
`SPOTFLOW_KEYSTORE_PASSWORD`, `SPOTFLOW_KEY_ALIAS` and `SPOTFLOW_KEY_PASSWORD`; CI decodes the keystore
from the `SPOTFLOW_KEYSTORE_BASE64` repository secret (plus the three others). The secrets are handed
only to the one workflow step that signs, and only for pushes to `main` and release tags: pull-request
builds are signed with the runner's debug key. With the key, debug and release builds are signed
identically, so every APK CI builds from `main` can update the previous one. Without it, local debug
builds use your machine's debug key and local release builds are unsigned. The release workflow omits the
APK unless all four signing secrets are configured. Missing or failing APK signing does not block the
library release or npm staging.

## Testing

1. **Unit (no hardware):**
   - `FrameCodecTest` — fragmentation/reassembly incl. the 23-byte MTU, multi-fragment messages, and
     malformed or incomplete input; dropping what a device may not send and ACK/NACK control frames, and
     `NEEDS_ACK`.
   - `ArtifactProtocolTest` — parsing artifact requests (and refusing malformed ones) and encoding the
     responses.
   - `DeviceCapabilitiesTest` — reading Capabilities of protocol 1.0 and 1.1 devices.
   - `MessageStoreTest`, `StoreAndForwardBufferTest` — the buffer: FIFO across tiers, the shared budget and
     fair eviction across devices, batched reads and deletes, opening lazily and falling back to RAM when
     the database is unusable, migration from per-device files, RAM-only mode.
   - `MqttUplinkBrokerTest` — the **real MQTT client** against a scripted local broker: a cancelled
     connect, a connection lost with a publish in flight, a broker that hangs up or refuses, desired
     configuration and OTA commands and their acknowledgement, the OTA subscription. This is what keeps the
     fake uplink used elsewhere honest.
   - `GatewaySessionTest` — the orchestration against fake BLE/MQTT: offline buffering, uploading after
     disconnect, link hand-over, several messages in flight, poison messages, waiting for the network,
     desired configuration incl. its re-send after a device reboot, session metadata re-sent after an MQTT
     reconnect, recovering buffers from an earlier run; OTA: subscribing after the session metadata and
     again for every session, OTA commands acknowledged only once the device has them, results, artifact
     transfers, devices without OTA.
   - `ArtifactServerTest` — artifact transfers as a device drives them: repeated requests, a download
     shared by devices and outliving the session that started it, failures, the size limit, eviction.
   - `HttpArtifactDownloaderTest` — the real download against a local HTTP server: the `OtaSecret`
     header, redirects (the secret kept from other hosts), status mapping, size limits, resuming.
   - `SpotflowGatewayTest` — the gateway's own logic against a fake platform, in virtual time: attached
     sessions, a rejected key, automatic backlog retry, Bluetooth off, data handed over across a restart.
   - `ManagedGatewayTest` — the managed layer driving the real gateway over simulated peripherals, in
     virtual time: scan retry and restart, the per-device reconnect loop, rejected keys and rejected
     devices, Bluetooth off/on, detaching, sharing the gateway with the app's own attachments.
   - `LinkConnectionTest` — the protocol core over a fake `BleLink`: framing at the link's frame size,
     timing every call (abandoned calls are left to settle, not cancelled), one call at a time, OTA
     commands' ACK/NACK and retransmission, turning the stream off on close.
   - `AttachmentTest` — `attach(link)` end to end: protocol order, every way an attachment ends,
     replacement after cleanup, duplicate devices, and device checks.
   - `GattClientTest`, `GattBridgeTest` — the native adapter and attach mode against a simulated
     peripheral: which callback completes which operation, the GATT queue (held for an operation nobody
     waits for any more), notifications, MTU tracking, reconnecting and detaching. They run
     on Android 8 and Android 15, covering both ways Android passes GATT values (through the
     characteristic before Android 13, as arguments since).
   - `NetworkMonitorTest` — following the phone's connectivity.
   - `DemoScreensTest` (in `app`) — the demo's screens come up and show what a real gateway, hosted by the
     real service, reports.
2. **On device:** flash the Device SDK BLE sample onto a supported board (e.g. TI CC2340, ESP32-C3/C6,
   Silicon Labs EFR32), install the demo app, enter an ingest key and tap **Start**. Verify diagnostics
   arrive in the Spotflow cloud, then exercise the resilience paths:
   - turn the **screen off** — relaying continues;
   - **restart the device** — the gateway reconnects and resumes;
   - toggle **airplane mode** — the buffer grows offline and drains when back online;
   - force a **core dump** — the full dump is delivered;
   - change the **minimal log severity in the portal** — with the device connected and while it is off;
     the portal leaves "Synchronizing" once the device applies it, and **Received** counts it;
   - **restart the device** after changing the severity — the configured severity is restored;
   - build the sample **with OTA** (its `ota.conf`) and `CONFIG_SPOTFLOW_BLE_REQUIRE_ENCRYPTION=y` —
     unpaired, the session fails with an error asking for pairing; paired with the phone, it relays as
     before and the demo shows a **Firmware transfer** line;
   - **deploy an update** to that device in the portal — the demo shows the firmware downloading, then the
     transfer's progress; the device reboots into the new firmware and the portal shows the update as
     done;
   - **interrupt an update** (move the device out of range, or turn Bluetooth off, mid-transfer) — once it
     is back, the transfer resumes where it stopped.

## License

[Business Source License 1.1](../LICENSE.md), on the same terms as the Spotflow Device SDK: the software may
be used, copied, modified and distributed for the purpose of interacting with the Spotflow Platform; any
other use needs written consent from Spotflow, s.r.o. Each version changes to Apache 2.0 four years after
it is published.
