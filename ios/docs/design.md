# Design: Spotflow BLE gateway for iOS

Status: draft, key decisions made 2026-12-08 (§2.1) · Reference implementation: [`gateway-android`](https://github.com/spotflow-io/gateway-android)
(`spotflow-ble-gateway` 0.1.x, React Native packages 0.1.1) · First consumer on iOS: SimpleLink Connect.

## 1. Goals

1. A Swift library that does on iOS what `io.spotflow.ble` does on Android: it speaks Spotflow BLE
   protocol 1.1 over a connection to a Device SDK device and relays its data to the Spotflow cloud. That
   covers telemetry, reported and desired configuration, session metadata, OTA, store-and-forward
   buffering, and device or gateway ingest keys.
2. **The same usage model.** The host app owns its BLE connections and *attaches* a link, or the library
   finds the devices itself (managed mode). The public types and their semantics match Android:
   `Attachment`, its states and how it ends, `DeviceError` kinds, diagnostics, and options.
3. **The same React Native API.** `@spotflow/react-native-ble-gateway` and its
   `react-native-ble-manager` driver work on iOS without changing the API. A React Native app such as
   SimpleLink Connect then enables the relay on iOS mostly by widening `Platform.OS === 'android'`.
4. The Android library stays the behavioral reference. The iOS port keeps its timings, limits, retry
   policies, and error mapping, and its tests use the same scenario names.

Non-goals for the first release:

- Relaying in the background with the screen off. The React Native package doesn't do this on Android
  either, and SimpleLink Connect shuts the gateway down when the app goes to the background.
- The managed gateway (the library scans and connects by itself). It is planned for a later phase
  (§9).
- Sharing code with Kotlin through Kotlin Multiplatform. See §3.

## 2. Decisions at a glance

| Topic | Decision |
| --- | --- |
| Port strategy | Port the Kotlin core to Swift by hand, with the same layering and the same internal seams (`GatewayPlatform`, `Uplink`, `BleConnection`, `ArtifactDownloader`). |
| Language, minimum OS | Swift 6 with strict concurrency; **iOS 15.1**, the minimum of React Native 0.81 and Expo 54, so host apps don't have to raise theirs. Nothing the core needs requires iOS 16 (§5.3). |
| Dependencies | One at runtime: the MQTT client. Everything else is a system framework: CoreBluetooth, Network, Security, CryptoKit, and SQLite3. |
| MQTT | **CocoaMQTT (`CocoaMQTT5`) behind the `Uplink` seam**, with a clean session and automatic inbound PUBACK. This gives up Android's ack-after-write guarantee and relies on the cloud resending desired configuration and OTA commands (§5.6). |
| Flash buffer | System SQLite, with the same schema and semantics as `MessageStore`. |
| Device-key queue IDs | HMAC-SHA256 (CryptoKit) under a random key kept in the Keychain (`…ThisDeviceOnly`). |
| Peripheral identity | `CBPeripheral.identifier` (UUID) replaces the Bluetooth MAC address everywhere. The Swift API calls it `peripheralID: UUID`. In JS it stays `address`, as an upper-case UUID string. |
| React Native | The **same npm packages** gain an iOS TurboModule (ObjC++ shim plus Swift). It implements the **unchanged** codegen spec `NativeSpotflowGateway.ts` and compiles the Swift core from sources shipped in the package, as Android does. The packages move to a **new repository** that pins both native libraries (§6.5). |
| Distribution | Native apps get a Swift package from this repository. React Native apps get the npm packages (podspec inside, sources vendored). The library is not published to CocoaPods trunk, which went read-only on 2 Dec 2026. |
| Build hosts | **macOS only.** Development and debugging run on a MacBook reached over the tailnet; GitHub Actions uses macOS runners. Linux builds are not supported. |
| BLE library gaps on iOS | **No patches to `react-native-ble-manager`** for the first release (OTA off). Write flow control is needed only for OTA, and upstream PR #1462 already fixes it. Error, disconnect, and MTU differences are handled in our driver (§6.4). |

### 2.1 Decision log

Decided on 2026-12-08:

| # | Question | Decision |
| --- | --- | --- |
| D1 | Weaker MQTT guarantees on iOS | **Accepted.** iOS acks cloud-to-device messages on arrival and uses a clean session. Recovery relies on the cloud resending desired configuration on connect and OTA on subscribe (§5.6). Follow-up: the platform team records this resend behavior as a contract. |
| D2 | MQTT client | **CocoaMQTT** (`CocoaMQTT5`). Its configuration is verified by tests, not by a separate spike (§5.6). |
| D3 | Where the React Native packages live | **A new repository** (working name `spotflow-io/gateway-react-native`). It pins `gateway-android` and `gateway-ios` and vendors both native sources into the npm packages (§6.5). |
| D4 | Identity in the Swift API | **`peripheralID: UUID`**; JS keeps `address`. |
| D5 | Build hosts | **macOS only**: the tailnet MacBook for development and debugging, macOS runners in CI (§8.4). No Linux support. |
| D6 | First-release scope | **Attach mode in Swift and the React Native iOS module.** SimpleLink Connect runs foreground only with OTA off. Managed mode, background relaying, and OTA through React Native come later (§10). |

Still open: how the two implementations stay in step (§8.3), which needs the Android maintainers. Also
the smaller items in §11.

## 3. Why a Swift port

The Kotlin library has 6,587 lines in its main sources and 6,268 in tests. The protocol and
orchestration logic carries no Android types: framing, ACK/NACK, CloudLink draining, the buffer pool,
and artifact serving. Everything platform-specific sits behind a few seams. Even so:

- **Kotlin Multiplatform** would still need new iOS code for MQTT (HiveMQ is JVM only), SQLite, the
  Keystore, `HttpURLConnection`, and the whole CoreBluetooth layer. Coroutines and `StateFlow` would
  leak into the Swift API. It would also make the React Native pod depend on a Kotlin/Native framework
  build.
- **A JS (TypeScript) gateway** inside React Native would not help native iOS apps. On Android it would
  also duplicate a core that is already native.
- A **Swift port** keeps the public API idiomatic and the dependencies down to one MQTT client. It also lets the
  React Native module compile the core from source, exactly as the Android module compiles
  `gateway/java`.

The cost is keeping two implementations in step. §8.3 describes how.

## 4. What is being ported

```mermaid
flowchart TB
    subgraph Public["Public API"]
        GW["SpotflowGateway<br/>attach · diagnosticsSnapshot · shutdown"]
        L["BleLink (host implements)"]
        PB["PeripheralBridge<br/>(GattBridge analog)"]
        MG["ManagedGateway<br/>(phase 3)"]
    end
    subgraph Core["Internal core (port of io.spotflow.ble)"]
        S["GatewaySession"]
        LC["LinkConnection<br/>timed calls · framing · ACK/NACK"]
        FC["FrameCodec · MessageType · DeviceCapabilities<br/>ArtifactProtocol · GattProfile"]
        CL["CloudLink / CloudLinkRegistry"]
        B["BufferPool · StoreAndForwardBuffer"]
        MS[("MessageStore<br/>SQLite3")]
        UP["MqttUplink → CocoaMQTT5<br/>(TLS, clean session)"]
        OTA["ArtifactServer · ArtifactCache<br/>URLSessionArtifactDownloader"]
        P["GatewayPlatform<br/>NWPathMonitor · CB state"]
    end
    GW --> S --> LC --> L
    PB -. implements .-> L
    MG --> PB
    S --> CL --> B --> MS
    CL --> UP
    S --> OTA
    GW --> P
```

Kotlin to Swift, file by file. Sizes are those of the Kotlin sources.

| Kotlin (`io.spotflow.ble`) | LOC | Swift counterpart | Notes |
| --- | --- | --- | --- |
| `protocol/FrameCodec`, `MessageType`, `Message`, `DeviceCapabilities`, `ArtifactProtocol` | 428 | same names | Pure logic; a direct port. |
| `protocol/GattProfile` | 102 | `GattProfile` | UUIDs and `readDeviceID(_:)`. `advertisesService` takes CoreBluetooth advertisement data instead of a `ScanResult`. |
| `transport/LinkConnection`, `BleConnection` | 453 | same | `BluetoothGatt` status constants become ATT codes (§5.5). Re-pairing detection by polling (`isRepairing`) is replaced by an error flag. |
| `transport/GattClient`, `GattBridge` | 474 | `PeripheralClient`, `PeripheralBridge` | Rewritten for CoreBluetooth (§5.10). |
| `GatewaySession`, `SpotflowGateway`, `BleLink`, `GatewayModel`, `GatewayOptions` | 925 | same | Coroutines are mapped to Swift concurrency (§5.3). |
| `CloudLink` (`CloudLink`, `InboundQueue`, `CloudLinkRegistry`) | 816 | same | The largest piece of logic; ported 1:1. |
| `cloud/StoreAndForwardBuffer`, `MessageStore` | 855 | same | SQLite3 C API. Schema v2 only; there is no legacy migration to carry. |
| `cloud/MqttUplink`, `MqttConfig`, `MqttExceptions`, `Uplink` | 527 | `MqttUplink` over CocoaMQTT5 | A clean session with automatic acks makes the HiveMQ quirk handling (tainted clients, redelivery matching) unnecessary (§5.6). |
| `cloud/DeviceKeyQueueIds` | 46 | same | Keychain plus CryptoKit. |
| `cloud/CloudEndpoint`, `CredentialsProvider` | 49 | same | |
| `ota/*` | 470 | same | `URLSession` replaces `HttpURLConnection` (§5.9). |
| `diagnostics/*` | 137 | same | Value types (`struct`). |
| `GatewayPlatform` | 171 | `GatewayPlatform`, `ApplePlatform` | `NWPathMonitor`; Bluetooth state from a passive `CBCentralManager` (§5.4). |
| `SpotflowLog` | 42 | `SpotflowLog` | Defaults to `os.Logger`. |
| `managed/*` | 1,092 | `ManagedGateway`, `ManagedPlatform`, `SpotflowScanner` | Phase 3. There is no foreground-service analog; see §9. |

## 5. The Swift library

### 5.1 Package layout

```
Sources/SpotflowBleGateway/
  SpotflowGateway.swift  BleLink.swift  Attachment.swift  GatewayOptions.swift  GatewayModel.swift
  GatewaySession.swift   CloudLink.swift  GatewayPlatform.swift  SpotflowLog.swift
  Protocol/    FrameCodec, MessageType, Message, DeviceCapabilities, ArtifactProtocol, GattProfile
  Transport/   LinkConnection, BleConnection
  CoreBluetooth/  PeripheralBridge, PeripheralClient, BleLinkError+CoreBluetooth
  Cloud/       CloudEndpoint, CredentialsProvider, StoreAndForwardBuffer, MessageStore,
               DeviceKeyQueueIds, Uplink, MqttUplink, MqttConfig, MqttErrors
  OTA/         ArtifactCache, ArtifactDownloader, ArtifactServer
  Diagnostics/ GatewayReport, DeviceDiagnostics
  Concurrency/ Deferred, StateCell, Timeout/Race helpers
  Bridging/    LinkHub, GatewayHolder, GatewayConfig   (@_spi(Bridging); used by the RN module, §6.2)
  Managed/     (phase 3)
```

There is a single target. Everything outside the public API is `internal`, which mirrors Kotlin's
explicit-API mode. Public API changes are checked in CI with `swift package
diagnose-api-breaking-changes <last tag>`, the counterpart of the Android `apiDump` check.

The protocol, session, cloud, and buffer code depends only on Foundation and SQLite3. CoreBluetooth,
Network, Security, and CocoaMQTT appear only in `CoreBluetooth/`, `ApplePlatform`, `MqttUplink`, and
`DeviceKeyQueueIds`. `GattRef` therefore uses Foundation's `UUID`, not `CBUUID`.

### 5.2 Public API

The shape mirrors Android. Names follow Swift conventions (`deviceID`, lower-camel-case enum cases).

```swift
public final class SpotflowGateway: Sendable {
    /// Throws `GatewayError.invalidOptions` for an option out of range.
    public init(credentials: any CredentialsProvider, options: GatewayOptions = .default) throws
    public static func usingDeviceIngestKeys(options: GatewayOptions = .default) throws -> SpotflowGateway

    /// Throws `GatewayError.shutDown`. Attaching the same peripheral again ends the previous attachment `.replaced`.
    public func attach(_ link: any BleLink) throws -> Attachment
    public func diagnosticsSnapshot() -> GatewayReport      // memory only, no I/O
    public func shutdown()                                 // returns at once; hands buffered data to flash
}

public protocol BleLink: AnyObject, Sendable {
    var peripheralID: UUID { get }                         // CBPeripheral.identifier
    var maxWritePayloadBytes: Int { get }                  // maximumWriteValueLength(for: .withoutResponse)
    func awaitDisconnect() async
    func read(_ ref: GattRef) async throws -> Data
    func writeWithoutResponse(_ ref: GattRef, frames: [Data]) async throws
    func enableNotifications(_ ref: GattRef, listener: any NotificationListener) async throws
    func disableNotifications(_ ref: GattRef) async throws
}

public protocol NotificationListener: Sendable {
    func onValue(_ value: Data)                            // serial, in arrival order, must not block
    func onError(_ error: BleLinkError)
}

public struct GattRef: Hashable, Sendable { public let service: UUID; public let characteristic: UUID }

public struct BleLinkError: Error, Sendable {
    public var message: String
    public var attStatus: Int?        // ATT error code, e.g. 5, 12 or 15 (CBATTError); Android's gattStatus
    public var pairingLost: Bool      // CBError.peerRemovedPairingInformation
    public init(message: String, attStatus: Int? = nil, pairingLost: Bool = false)
    public init(_ error: any Error)   // maps CBATTErrorDomain / CBErrorDomain (§5.5)
}

public final class Attachment: Sendable {
    public let peripheralID: UUID
    public var state: AttachmentState { get }
    public var stateUpdates: AsyncStream<AttachmentState> { get }   // current state first; finishes after .ended
    public func awaitEnd() async throws -> AttachmentEnd             // throws only CancellationError
    public func detach()
}

public enum AttachmentState: Sendable, Equatable { case starting, ready(deviceID: String), ended(AttachmentEnd) }
public struct AttachmentEnd: Sendable, Equatable {
    public enum Reason: Sendable { case detached, replaced, disconnected, failed }
    public let reason: Reason; public let error: DeviceError?
}
public struct DeviceError: Error, Sendable, Equatable {
    public enum Kind: Sendable { case authRejected, cloudUnreachable, bluetooth, pairingRequired, duplicateDevice, deviceIngestKey }
    public let kind: Kind; public let message: String; public let attStatus: Int?
}

public struct GatewayOptions: Sendable, Equatable {
    public var endpoint = CloudEndpoint.production         // mqtt.spotflow.io:8883
    public var ramBufferBytes = 1 << 20
    public var flashBufferBytes = 49 << 20                 // 0 = RAM only
    public var otaEnabled = true
    public var otaMaxArtifactBytes = 32 << 20
    public var storageDirectory: URL? = nil                // default: Application Support/io.spotflow.ble (App Groups)
    public static let `default` = GatewayOptions()
}

public protocol CredentialsProvider: Sendable { func ingestKey(deviceID: String) async throws -> String }
public struct StaticIngestKey: CredentialsProvider { public init(_ key: String) }

public enum GattProfile {                                  // UUIDs as UUID, plus CBUUID conveniences
    public static let service: UUID /* 26530001-81E5-4861-82AE-2C92E6887922 */ // … characteristics 0002–0007
    public static func readDeviceID(_ link: any BleLink) async throws -> String
}

// GatewayReport, DeviceReport, BufferUsage, FirmwareTransfer: structs with the same fields as on Android.
// DeviceReport.address becomes peripheralID: UUID.
```

Deliberate differences from Android:

- `Context` goes away. The option `storageDirectory` covers the only use of it, the file locations.
- `address: String` becomes `peripheralID: UUID`. iOS has no MAC addresses (§5.4).
- Swift has no Kotlin-style `StateFlow`. `state` and `stateUpdates` are its counterparts, and
  `awaitEnd()` is unchanged apart from throwing `CancellationError` when its waiter is cancelled.
- The initializers throw for invalid options: Swift options are a plain struct, validated on use rather
  than by a builder.
- `BleLinkError.pairingLost` is new. iOS reports a lost pairing as an error on the operation, while
  Android detects it by polling the bond state.

### 5.3 Concurrency model

Kotlin runs everything on `Dispatchers.IO` and protects shared state with monitors, `Mutex`, and
channels. The Swift port keeps that structure. The table shows the mapping.

| Kotlin | Swift |
| --- | --- |
| `CoroutineScope(SupervisorJob())` per gateway, with child jobs | A gateway-owned task registry (a set of `Task`s, cancelled on `shutdown`); child `Task`s per session and per CloudLink. |
| `transportScope`, so abandoned link calls keep running | Unstructured `Task`s that don't inherit cancellation; the caller awaits them with a timeout. |
| `withContext(NonCancellable)` cleanup | `await Task { … }.value`: a new unstructured task is not cancelled with its parent. |
| `CompletableDeferred` | `Deferred<T>`: a lock plus a continuation list, safe with many awaiters and with cancellation. |
| `StateFlow`/`MutableStateFlow` | `StateCell<T>`: current value plus `AsyncStream` subscribers. |
| `Channel(CONFLATED)`, `Channel(UNLIMITED)` | `AsyncStream` with `.bufferingNewest(1)` or `.unbounded`. |
| `withTimeoutOrNull`, `select {}` | `withTimeout(_:clock:)` and `race(...)` helpers built on `withThrowingTaskGroup`. |
| `synchronized`, `@Volatile` | A small lock wrapper over `os_unfair_lock` (`OSAllocatedUnfairLock` and `Synchronization` need iOS 16 and 18). |
| Blocking SQLite on `Dispatchers.IO` | A dedicated serial `DispatchQueue` inside `MessageStore`. The pool lock is never held across a suspension point. |
| Injected `TestDispatcher` (virtual time) | An injected `GatewayClock` protocol (`now`, `sleep(until:)`). Swift's own `Clock` needs iOS 16; this protocol is a few lines. Tests use a manual clock (§8.1). |

**Ordering pitfall.** Kotlin relies on `CoroutineStart.UNDISPATCHED` in three places to keep issue
order. In the windowed MQTT publish, it keeps wire order. In `JsLinkHub`, it makes calls join the
per-address queue in order. In `LinkConnection`, it starts link calls. Swift `Task`s give no start-order
guarantee. Each of these places therefore gets a **synchronous enqueue** that returns a handle to await:

- `MqttUplink.publish(...)` calls CocoaMQTT's `publish`, which is itself a synchronous, ordered
  enqueue. It then awaits the PUBACK for the returned message ID.
- `LinkHub` keeps a FIFO per peripheral and enqueues synchronously.

CoreBluetooth objects aren't `Sendable`. They stay on the queue of their `CBCentralManager`, and
`PeripheralClient` is the only thing that touches them.

### 5.4 Platform seam and peripheral identity

`GatewayPlatform` keeps its Android shape: `online`, `start(onBluetoothOff:)`, `stop()`,
`createUplink`, and `artifactDownloader`. `isRepairing` is dropped; §5.5 explains why.

- **Network:** `NWPathMonitor`, with `online = path.status == .satisfied`. As on Android, the value
  starts as `true` and stays `true` if the path can't be observed.
- **Bluetooth off:** a passive `CBCentralManager` with `CBCentralManagerOptionShowPowerAlertKey: false`
  and its own queue. It is created **only if `CBManager.authorization == .allowedAlways`**, so that
  creating a gateway never shows the Bluetooth permission prompt. Without it, the gateway relies on
  links that report their disconnect. CoreBluetooth does not reliably report `didDisconnect` for each
  peripheral when the radio powers off, which is why `react-native-ble-manager` synthesizes those
  callbacks. Watching the state ourselves keeps the Android behavior where "Bluetooth off ends every
  session `DISCONNECTED`".
- **Identity:** `CBPeripheral.identifier` is stable for one peripheral on one phone. It is not the
  device's address, and other phones see a different UUID. Sessions, replacement (`REPLACED`), and
  diagnostics are keyed by it. Every identifier shown to users or crossing the JS bridge is upper case
  (`UUID.uuidString`), which matches Android's upper-case MAC addresses.

### 5.5 BLE errors and pairing on iOS

iOS has no bonding API and no equivalent of Android's `BOND_BONDING` signal:

- Pairing starts when the device answers a read with "insufficient authentication/encryption". iOS shows
  its own pairing alert and then repeats the read. The read completes only after the user responds.
- A device that has lost its pairing (it was reset or cleared its bonds) fails with
  `CBErrorDomain` code 14, `peerRemovedPairingInformation`. The user has to tap **Forget This Device**
  in **Settings › Bluetooth**. No API can do it.

Error mapping (`BleLinkError.init(_ error:)` and the bridge drivers):

| iOS error | `BleLinkError` | Gateway outcome |
| --- | --- | --- |
| `CBATTErrorDomain` 5, 15, 12 (insufficient authentication, encryption, or key size) | `attStatus` = code | `PAIRING_REQUIRED`, as `needsPairing()` decides on Android. |
| `CBErrorDomain` 14 (`peerRemovedPairingInformation`) | `pairingLost = true` | `PAIRING_REQUIRED`, with a message that says to forget the device in Settings. This replaces Android's `PairingLostException` path. |
| `CBErrorDomain` 15 (`encryptionTimedOut`) | `pairingLost = false`, no `attStatus` | `BLUETOOTH`. `CBError` codes collide with ATT codes, so **never** pass a `CBErrorDomain` code as `attStatus`. |
| Peripheral disconnected | signalled through `awaitDisconnect()` first, as on Android | `DISCONNECTED` |

The 10-second budget for reads during setup assumes the read completes on its own. On iOS, the first
encrypted read is held while the pairing alert is shown. That read is the Device ID, or the Ingest Key
in device-key mode. **Proposal:** before the session reaches the streaming state, allow setup reads
`35 s` on iOS. That is longer than the 30 s ATT transaction timeout. It is also an open question, to be
settled on hardware (§11).

### 5.6 MQTT client

What the Android gateway relies on (from `MqttUplink.kt` and the `Uplink` contract):

- MQTT 5 over TLS on port 8883, validated against the system trust store.
- `cleanStart = false` and a session expiry of 3600 s; username = device ID, password = ingest key.
- QoS 1 publishes, up to 16 in flight, sent in order. A connection loss fails them at once and says
  whether the broker hung up deliberately.
- **Manual PUBACK for inbound QoS 1** on `config-cbor-c2d/#` and `ota-cbor-c2d/#`. A message is
  acknowledged only after it was written to the device, or after the device sent ACK. Subscriptions
  match by topic prefix.
- CONNACK, PUBACK, and DISCONNECT reason codes: auth rejection, quota (`QUOTA_EXCEEDED`), and the list
  of broker-side disconnect reasons.
- No retransmission inside the client. CloudLink resends from its buffer.

No maintained Swift client offers the manual PUBACK. CocoaMQTT5 acknowledges a QoS 1 message as soon as
it arrives (`CocoaMQTT5.swift`, `didReceive(_:publish:)`), and so does mqtt-nio
(`MQTTChannelHandler.swift`). The AWS IoT Swift SDK has manual acks, but it brings the aws-crt C
libraries with it.

**The manual ack is a second safety net, and iOS can do without it.** The Android README documents two
behaviors of the cloud:

- It sends a device's desired configuration whenever an MQTT connection is established.
- It resends an unfinished OTA update on every subscription to `ota-cbor-c2d`.

So whatever an automatic ack loses comes back. A message acked but not yet written dies with the
process, and the next connection, or the next subscription, which happens on every BLE session,
delivers it again. **Decision: use an existing client and relax these two points on iOS:**

| Android guarantee | iOS |
| --- | --- |
| A C2D message is acked to the broker only after the device has it. | Acked on arrival. Pending desired configuration and OTA commands wait in memory, in the same queue as on Android; a resend that matches the message waiting joins it. After a restart, the cloud's resend on connect or subscribe restores them. |
| A persistent session (`cleanStart = false`, expiry 3600 s) also holds C2D messages while the gateway is offline. | A clean session. Offline messages are restored the same way. This also keeps the client from storing and resending publishes by itself. CocoaMQTT would otherwise persist every unacked QoS 1 payload in `UserDefaults`. |
| No retransmission inside the client. | CocoaMQTT retries unacked publishes after `deliverTimeout`. Set it above the 20 s stall timeout, so CloudLink's reconnect gets there first. Any duplicates fit the at-least-once contract that already applies. |

**Library: CocoaMQTT** (EMQX, `CocoaMQTT5`; 2.3.x, see below):

- It installs through both SPM and CocoaPods. Its released versions stay installable from the read-only
  trunk.
- `publish` queues messages in call order and keeps a configurable in-flight window (set to 16).
  Ordering therefore needs no synchronous-enqueue work of ours.
- It reports per-message PUBACK reason codes (`didPublishAck`), the CONNACK reason, and the DISCONNECT
  reason with its source. Those are what `MqttAuthError`, `UplinkThrottled`, and
  `UplinkDisconnected(rejectedByBroker:)` are derived from.

mqtt-nio is the cleaner async/await API. But it brings swift-nio and six other packages, its 3.x line is
still a release candidate, and a React Native pod could include it only through RN's `spm_dependency`
helper.

CocoaMQTT is the chosen library (D2), pinned to 2.3.x. Two findings from the first hardware run:

- CocoaMQTT 2.4 drops a connection whose CONNACK carries an Assigned Client Identifier although the
  client supplied one. The Spotflow broker sends one, so 2.4 never connects. Worth raising both with
  EMQX and with the platform team (the property is meant for clients that sent an empty ID).
- CocoaMQTT 2.3's TLS socket sets no server name, so there is no SNI (the broker aborts the handshake)
  and no host-name check of the certificate. `MqttUplink` sets `kCFStreamSSLPeerName` itself.

Its configuration in `MqttUplink`:

- `cleanSession = true`, so CocoaMQTT neither stores nor resends anything by itself.
- `autoReconnect = false`, because CloudLink owns reconnecting.
- `inflightWindowSize = 16`.
- `deliverTimeout` above the 20 s stall timeout (2.3 resends an unacknowledged publish after it, even
  on the same connection).
- `keepAlive = 60`.
- TLS against the system trust store, with the broker's host as the peer name.

`MqttUplinkBrokerTests` pins the library behavior we depend on (§8.1), so a CocoaMQTT upgrade that
changes it fails CI. A staging test checks the cloud's resend on connect and on subscribe (D1). Only
`MqttUplink` imports CocoaMQTT, so replacing it later stays local.

### 5.7 Store-and-forward on iOS

- `MessageStore` uses `sqlite3` directly. It keeps the same table
  (`q(device, seq, topic, payload, len, PRIMARY KEY(device, seq))`), WAL mode, batching (one transaction
  per enqueue or remove batch), queue prefixes (`gateway:` / `device:`), eviction, `handoffs`, and the
  per-row overhead (96 bytes). There are no legacy per-device files to migrate.
- **Location:** `<storageDirectory>/spotflow_buffer.db`, by default in Application Support. The
  directory is excluded from backups (`isExcludedFromBackup`).
- **File protection:** `.completeUntilFirstUserAuthentication`. With `.complete`, the database cannot be
  opened while the phone is locked, and the gateway would drop to RAM only (`flashAvailable = false`).
- **iOS-specific addition:** iOS terminates suspended apps without warning, and anything in the RAM tier
  is then lost. When `UIApplication.didEnterBackgroundNotification` fires (only under
  `#if canImport(UIKit)` and outside app extensions), the gateway spills its RAM tier to flash inside a
  `beginBackgroundTask`. It does the same while `shutdown()` hands data over.

### 5.8 Device-provisioned ingest keys

`DeviceKeyQueueIds` is ported with the same MAC input: four length-prefixed fields, `host`, `port`,
`deviceId`, and `ingestKey`. The output is `"device:" + hex`.

The HMAC key is 32 random bytes from `SecRandomCopyBytes`, stored as a generic-password item
(`service = io.spotflow.ble.device-key-queue.v1`, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`).
The HMAC itself is computed with CryptoKit's `HMAC<SHA256>`.

Unlike the Android Keystore key, this key is held in process memory while in use. The docs say so; the
threat model is unchanged, because the queue ID only has to be unguessable without the device's key.
The ingest key itself is never stored, as on Android. Keychain items can outlive an app reinstall. That
is harmless: a fresh database plus an old key just means no backlog matches.

### 5.9 OTA

`ArtifactServer` and `ArtifactCache` are ported 1:1: the four-entry LRU, one shared download per
artifact, downloads that outlive the session, and the limits. The downloader uses
`URLSessionConfiguration.ephemeral` and downloads into `Caches/io.spotflow.ble/ota/<run-id>`:

- HTTPS only.
- `Authorization: OtaSecret <secret>` is sent only to the original host. `willPerformHTTPRedirection`
  removes the header on a cross-host redirect, and at most 5 redirects are followed.
- An interrupted download resumes with `Range`.
- 3 attempts, the size cap, and the same mapping of failures to device statuses (401/403/404 → "access
  denied"; network or 5xx → "transient").
- URLs and secrets are never logged.

### 5.10 `PeripheralBridge`: attaching a `CBPeripheral` the app owns

This is the counterpart of `GattBridge`, for native apps that use CoreBluetooth directly.

```swift
let bridge = PeripheralBridge(peripheral, delegate: myPeripheralDelegate)  // installs itself as peripheral.delegate
// After connecting and discovering the Spotflow service:
let attachment = try gateway.attach(bridge.link())

// In the app's CBCentralManagerDelegate:
func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
    bridges[p.identifier]?.peripheralDidDisconnect(error: error)
}

// The app's own GATT operations while attached:
try await bridge.runExclusive { peripheral in … }
```

- **Delegate proxy.** A `CBPeripheral` has only one delegate. The bridge implements the callbacks it
  needs, forwards each one to the app's delegate afterwards, and passes every other selector on through
  `responds(to:)` and `forwardingTarget(for:)`. The app keeps receiving every event, as it does with
  `GattBridge`.
- **Disconnects** belong to `CBCentralManagerDelegate`, which the bridge cannot see. The app forwards
  them, as shown above. Bluetooth power-off is covered by the platform (§5.4).
- **Write flow control.** The bridge calls `writeValue(_:for:type: .withoutResponse)` only while
  `canSendWriteWithoutResponse` is true, and otherwise waits for
  `peripheralIsReady(toSendWriteWithoutResponse:)`. The call resolves after the last frame has been
  handed to the stack. Without this, iOS silently drops writes, which would break OTA artifact
  responses (up to 4 KiB per read, i.e. tens of frames).
- **MTU.** `maxWritePayloadBytes` is `maximumWriteValueLength(for: .withoutResponse)`, read before each
  message is framed. iOS negotiates the MTU by itself, so there is no `requestMtu`.
- **Discovery.** The host discovers the Spotflow service. The bridge discovers its characteristics
  itself, inside its queue, if the host has not done so already.
- **Queueing.** As in `GattClient`, operations run one at a time, matched to the callbacks for their own
  characteristic. Results for characteristics the bridge did not ask about go to the app's delegate.
- **Notifications** need `setNotifyValue(true)` and its `didUpdateNotificationStateFor` callback. Values
  arrive in `didUpdateValueFor`. The bridge registers the listener before writing the CCCD.

## 6. React Native

### 6.1 Target: the same JS, a second native implementation

```mermaid
flowchart LR
    subgraph JS["JS (unchanged API)"]
        APP["App: createGateway · RelaySession · attach"]
        BR["bridge.ts · relay-session.ts"]
        DRV["ble-manager driver<br/>(BleLink over BleManager)"]
    end
    subgraph iOS["iOS native"]
        MOD["RNSpotflowGateway.mm<br/>(codegen spec, events)"]
        IMPL["SpotflowGatewayModuleImpl.swift"]
        HUB["LinkHub · GatewayHolder · GatewayConfig<br/>(@_spi(Bridging) in the core)"]
        CORE["Swift core (vendored sources)"]
    end
    BLEM["react-native-ble-manager (iOS)<br/>CBCentralManager"]
    APP --> BR <--> MOD --> IMPL --> HUB --> CORE
    MOD -- "onLinkRequest" --> BR --> DRV --> BLEM
    DRV -- "resolveRequest / pushNotification" --> BR
```

The codegen spec `src/NativeSpotflowGateway.ts` stays **as it is**, with one optional addition (§6.3).
Calls, events, IDs (`gatewayId`, `linkId`, `requestId`, `attachmentId`, notification `seq`), and error
codes (`E_INVALID_OPTIONS`, `E_GATEWAY`, `E_NOT_CONFIGURED`, `E_INVALID_ADDRESS`, `E_LINK_DOWN`,
`E_BLE`) mean the same on both platforms.

### 6.2 The iOS module

New files in `packages/ble-gateway/` of the React Native repository (§6.5):

| File | Role |
| --- | --- |
| `SpotflowReactNativeBleGateway.podspec` | `platforms ios 15.1`, `swift_versions 6.0`, `source_files "ios/**/*.{h,mm,swift}"`, `dependency "CocoaMQTT", "~> 2.4"`, `frameworks CoreBluetooth Network Security CryptoKit`, `library sqlite3`, privacy-manifest resource bundle, and `install_modules_dependencies(s)`. |
| `ios/RNSpotflowGateway.{h,mm}` | The TurboModule: `RCT_EXPORT_MODULE(SpotflowGateway)`; subclasses `NativeSpotflowGatewaySpecBase`; returns `NativeSpotflowGatewaySpecJSI`. Forwards every call to the Swift implementation and passes it blocks that call `emitOnLinkRequest:` and `emitOnAttachmentState:`. Implements `invalidate`. |
| `ios/SpotflowGatewayModuleImpl.swift` | A port of `SpotflowGatewayModule.kt`, with the same error codes and messages. GATT values are never logged. |
| `ios/gateway/**.swift` | The Swift core, copied by `pnpm bundle-ios` (generated and gitignored, like `android/gateway`). |
| `ios/PrivacyInfo.xcprivacy` | Declares the required-reason APIs the core uses (e.g. file timestamps, if the cache uses them). No tracking, no data collection. |

The Objective-C class is named `RNSpotflowGateway` so it can't clash with the core's `SpotflowGateway`.
`package.json` maps the two:

```json
"codegenConfig": {
  "name": "SpotflowGatewaySpec", "type": "modules", "jsSrcsDir": "src",
  "android": { "javaPackageName": "io.spotflow.reactnative" },
  "ios": { "modulesProvider": { "SpotflowGateway": "RNSpotflowGateway" } }
}
```

Other package changes: `react-native.config.js` drops `ios: null`; `files` adds the podspec and `ios/`;
`scripts/pack-release.sh` checks for them.

How the pieces behave:

- **`LinkHub`** ports `JsLinkHub.kt`. It keeps a process-wide FIFO per peripheral, shared between React
  contexts, and requests are numbered per link. A request the caller stopped waiting for still holds the
  queue until JS settles it or the link drops. Notifications are checked by `seq`; a gap fails the
  attachment. On a disconnect, `awaitDisconnect` is signalled first, then pending calls fail. The hub
  and `GatewayHolder` live in the core under `@_spi(Bridging)`, so that `swift test` covers them by
  porting `JsLinkHubTest` and `GatewayConfigTest`. A Flutter or Capacitor plugin could reuse them later.
- **`GatewayHolder`** works as on Android: a process singleton. `configure` with equal options returns
  the same ID, which happens after a JS reload. Different options shut the old gateway down, hand its
  data over through flash, and return a new ID.
- **Address validation:** `attach` rejects with `E_INVALID_ADDRESS` unless `UUID(uuidString:)` parses
  the address. Android checks for a MAC address instead.
- **Threading:** methods run on the module's serial method queue, which preserves the order of `void`
  calls such as `pushNotification`. `openLink` is synchronous, as on Android. Events can be emitted from
  any thread; codegen's emitters hop to the JS thread.
- **`invalidate`**, called on a JS reload, marks every JS-served link disconnected (attachments end
  `DISCONNECTED`) and cancels pending `readDeviceId` calls. The gateway survives in `GatewayHolder`.

### 6.3 Shared JS changes (`@spotflow/react-native-ble-gateway`)

- `requireNative()` accepts `ios`, and `E_UNSUPPORTED_PLATFORM` stays for other platforms. Add
  `export const isSupported = Platform.OS === 'android' || Platform.OS === 'ios'`, so apps stop
  hard-coding the check.
- `BleLink.address` is documented per platform. Android: the MAC address, upper case. iOS: the
  CoreBluetooth peripheral identifier, upper case. `DeviceReport.address` and diagnostics follow the
  same rule.
- `BleLinkError` gains `pairingLost?: boolean`. The spec's `rejectRequest` and `notificationError` get a
  `pairingLost: boolean` argument; Android passes it along and ignores it. Both native implementations
  ship in the same package version, so changing the spec is safe.
- The `PAIRING_REQUIRED` text in `types.ts` gains the iOS remedy: pair when iOS asks; after a device
  reset, forget the device in Settings › Bluetooth.

### 6.4 The `react-native-ble-manager` driver on iOS

`react-native-ble-manager` 12.6.1 and 13.0.1 have identical iOS sources. They differ from Android in the
ways below. Only rows 3–5 need work for the first release, and all of that work is in **our driver**.
Nothing in `react-native-ble-manager` has to be patched.

| # | Behavior (file: `ios/SwiftBleManager.swift`) | Effect | Needed? |
| --- | --- | --- | --- |
| 1 | `writeWithoutResponse` never checks `canSendWriteWithoutResponse` and resolves right after `writeValue` (l. 1005–1068). | Once CoreBluetooth's send queue is full, further frames are dropped silently. The gateway writes to the device only for desired configuration (usually one frame), OTA commands, and OTA artifact responses (up to 4 KiB, i.e. tens of frames back to back). | **Not for the first release** (SimpleLink Connect runs with `otaEnabled: false`). Required before OTA through React Native. **Reported upstream:** PR [#1462](https://github.com/innoveit/react-native-ble-manager/pull/1462), "fix(ios): write without response flow control", opened by another user on 19 Nov 2026 and in active review with the maintainer. We wait for a release that includes it; no patch. OTA commands would survive drops anyway, because the device ACKs or NACKs and the gateway retransmits. Artifact responses would not reliably survive them. |
| 2 | A failed CCCD write calls the callback with a raw `NSError` (l. 2099–2110). New-architecture TurboModules turn it into `undefined` (`RCTTurboModule.mm`, `convertObjCObjectToJSIValue`). | `startNotification` would resolve even though notifications are off. | **No.** Enabling the TX stream is the last step of setup. By then the gateway has already read the encrypted Device ID (and the Ingest Key), so pairing is done and the CCCD write has nothing left to fail on. If it still failed, the attachment would look `ready` but relay nothing. Nothing would be lost or corrupted. **Not reported upstream** (no issue or PR found); worth a one-line upstream PR (`errorPayload(error)`) as hygiene. |
| 3 | CoreBluetooth errors arrive as `{code, domain, message}` objects. The driver's `toError` turns them into `"[object Object]"`. | The pairing status is lost, so `PAIRING_REQUIRED` turns into `BLUETOOTH` and the app can't tell the user to pair. | **Yes, in the driver** (a few lines). Read `message`. Set `gattStatus = code` only for `CBATTErrorDomain`, and `pairingLost` for `CBErrorDomain` code 14. |
| 4 | Pending operations fail with `"Peripheral did disconnect: <id>"` **before** the disconnect event (l. 1351). | The driver doesn't recognize the message, so the attachment ends `FAILED` instead of `DISCONNECTED`. SimpleLink Connect shows `failed`. | **Yes, in the driver** (one regex). |
| 5 | `requestMTU` rejects with "Not supported". | Only the gateway's own writes are affected, which are rare without OTA. They fall back to 20-byte frames. | **Small, in the driver:** a `maxWritePayloadBytes` option filled from `getMaximumWriteValueLengthForWithoutResponse`. |
| 6 | Peripheral IDs are lower-case UUIDs, and lookups need the exact key. | — | No. The driver already keeps `peripheralId` for library calls and the upper-cased form for `address`. |

**Rejected alternative: a native link over a second `CBCentralManager`.** The iOS module could connect
to the same peripheral through its own central manager and leave JS out of the GATT path entirely. That
would avoid rows 1–3 and the JS round trip for notifications. But our connection would keep the link up
after the host calls `BleManager.disconnect()`, which breaks "the host owns the connection". It would
also add a second notification subscription and behave differently from Android. We may revisit it as
an optional fast path once the JS route works.

### 6.5 Packaging and release

- CocoaPods trunk is read-only since 2 Dec 2026, so the library is not published there. React Native
  autolinking installs the podspec from `node_modules` (`:path`), which still works. The one
  dependency, CocoaMQTT, resolves to versions already on trunk. Releases after the freeze would need
  RN's `spm_dependency` helper, which RN 0.81 has.
**A new repository for the React Native packages** (D3). Working name:
`spotflow-io/gateway-react-native`.

```
gateway-react-native/
  native/gateway-android/   git submodule, pinned to a release tag
  native/gateway-ios/       git submodule, pinned to a release tag
  packages/ble-gateway/                (android/, ios/, src/, podspec)
  packages/ble-gateway-ble-manager/
  example/                  minimal RN 0.81 app: builds both platforms in CI
  scripts/  bundle-android.mjs  bundle-ios.mjs  pack-release.sh  prepare-alpha.mjs  copy-license.mjs
  LICENSE.md                (same BUSL terms as the native repositories)
```

- **Moving out of `gateway-android`.** `react-native/` moves with its history (`git filter-repo
  --subdirectory-filter react-native`). The npm package names stay the same. The `repository` fields
  point to the new repository, and `gateway-android`'s README links there instead of to `react-native/`.
- **Pinning.** Submodules pin exact native commits, which a PR diff shows when they change. Dependabot
  can propose updates to them. The npm package records which native versions it bundles. A bump that
  changes behavior links to the native release notes.
- **Bundling.** `bundle-android.mjs` keeps its current job: it runs Gradle in
  `native/gateway-android` to resolve the POM dependencies and copies the Kotlin sources. It needs JDK
  17 and the Android SDK. `bundle-ios.mjs` copies `native/gateway-ios/Sources/SpotflowBleGateway/**`
  into `ios/gateway/`. `prepack` runs both, then `build`.
- **CI.**
  - Ubuntu: typecheck, the TS tests, and the Android bundle plus example build.
  - macOS runner: the iOS bundle, `pod install`, and `xcodebuild` of the example for the simulator,
    once with static libraries and once with `use_frameworks! :linkage => :static` (Expo apps use both).
- **Publishing.** Copy `publish-alpha.yml` and the npm part of `release.yml` from `gateway-android`. Then
  update npm trusted publishing for both packages to the new repository's workflows and environments
  (`npm-alpha`, `npm-release`), and remove the old publishers. The flow stays the same: maintainers
  approve staged packages with 2FA. `gateway-android`'s `release.yml` stops packing npm tarballs.
- **Versioning.** The npm version moves independently of the native libraries. A single npm version
  covers both platforms.

## 7. SimpleLink Connect on iOS

Changes on top of the `spotflow/android-ble-relay` branch:

| Area | Change |
| --- | --- |
| iOS deployment target | No change: the library supports 15.1, the app's current target. |
| Platform gate | `SpotflowContext.tsx:25` `supported = Platform.OS === 'android'` becomes `isSupported` from the package. The same applies in `useSpotflowDiscovery` and `useSpotflowInspector`, and to the row in `SettingsModal`. |
| Bond check | `isBonded` calls `getBondedPeripherals`, which rejects on iOS ("Not supported"). On iOS, skip the check: the encrypted Device ID or Ingest Key read makes iOS show its pairing alert. |
| MTU | `requestMtu` rejects on iOS. Use the driver's `maxWritePayloadBytes(id)` helper and pass it to `bleManagerLink`. `handleRequestMTU` stays Android-only. |
| Pairing UI (`SpotflowRelayStatus.tsx`) | iOS has no `createBond`/`removeBond`. `pairing` offers **Retry**, which attaches again and makes iOS ask again. `pairing-lost` explains how to forget the device in **Settings › Bluetooth**, then **Retry**. The text says "iOS" or "Android" as appropriate. `onPeripheralDidBond` never fires on iOS. |
| `react-native-ble-manager` | No change and no patch. Enabling OTA on iOS later needs a version that includes PR #1462. |
| Lifecycle | No change. The gateway runs only in the foreground, and AppState handling shuts it down in the background. The core's flush-on-background (§5.7) makes that shutdown safe on iOS. |
| `Info.plist` | No change for foreground use: `NSBluetoothAlwaysUsageDescription` is already there. No `UIBackgroundModes`. |

## 8. Testing and parity

### 8.1 Unit tests (`swift test` on macOS)

The Kotlin suites are ported by name. Their scenarios are the behavioral spec.

| Kotlin suite | Swift suite | Harness |
| --- | --- | --- |
| `FrameCodecTest`, `ArtifactProtocolTest`, `DeviceCapabilitiesTest`, `GatewayOptionsTest`, `MqttUplinkTest` | same | Pure logic, plus shared fixtures (§8.3). |
| `MessageStoreTest`, `StoreAndForwardBufferTest` | same | Real SQLite in a temporary directory. |
| `DeviceKeyQueueIdsTest` | same | Injected fixed key; checked against the same vector as Kotlin. |
| `LinkConnectionTest`, `AttachmentTest`, `GatewaySessionTest`, `SpotflowGatewayTest`, `ArtifactServerTest` | same | `FakeLink`, `FakeUplink`, `FakePlatform`, and a manual clock. |
| `MqttUplinkBrokerTest` | `MqttUplinkBrokerTests` | `MqttUplink` over the real CocoaMQTT against `ScriptedBroker` ported to `NWListener` (plain TCP). It pins the library behavior we rely on: reason codes, the retry timer, and no storage with a clean session. |
| `HttpArtifactDownloaderTest` | same | A local HTTP server (`NWListener`) for redirects, header stripping, and `Range`. |
| `GattClientTest`, `GattBridgeTest` | `PeripheralClientTests` | `CBPeripheral` can't be faked, so `PeripheralClient` runs against an internal `PeripheralProtocol` that a fake implements. |
| RN `JsLinkHubTest`, `GatewayConfigTest` | `LinkHubTests`, `GatewayConfigTests` | `@_spi(Bridging)` |

Virtual time is the hardest part of the port. Kotlin's `runCurrent()` and `advanceTimeBy()` need a
manual clock **and** deterministic scheduling of tasks. Use a manual `GatewayClock` and
`swift-concurrency-extras` `withMainSerialExecutor`, the latter as a test-only dependency. Consumers get
no runtime dependency from it.

### 8.2 On hardware

Run the Android README's checklist unchanged: screen off (n/a in phase 1), device restart, airplane
mode, core dump, log severity from the portal, severity restored after a device restart, OTA with
encryption, an interrupted OTA. Add these iOS cases:

- the pairing alert during the first encrypted read: accept, decline, and let it time out;
- a device reset while bonded, which should give `pairingLost`, then "Forget This Device", then Retry;
- the Control Center Bluetooth toggle (it disconnects accessories without powering the radio off)
  compared with Settings › Bluetooth off;
- relaying with the phone locked, which needs file protection to allow flash writes;
- the app going to the background and back in SimpleLink Connect, checking that buffered data survives
  the iOS suspension;
- a JS reload while relaying.

### 8.3 Keeping two implementations in step

- **Conformance fixtures.** JSON vectors for framing (including the 23-byte MTU and malformed input),
  artifact requests and responses, capabilities, and HMAC queue IDs under a fixed key. The same files
  live in both repositories, and CI compares their hashes.
- **The Android README stays the behavioral spec.** A change to protocol behavior, timing, or limits
  needs a matching issue in the other repository. Constants keep their Kotlin names in an `enum Timing`
  in Swift, so they can be compared side by side.
- **Versions:** the protocol version and the public API move in step. The npm package records both
  native versions it bundles.

Status: proposed. It needs the Android maintainers' agreement.

### 8.4 Build hosts and CI (D5)

- **Development:** the MacBook on the tailnet, with Xcode and a test iPhone attached for hardware runs
  and debugging. Code can be edited anywhere. Builds, tests, and debugging run on the Mac, e.g.
  `ssh <mac> 'cd gateway-ios && swift test'` over Tailscale, or Xcode directly.
- **Package platforms:** `.iOS("15.1")` plus `.macOS(.v13)`. The macOS platform exists so `swift test`
  runs on the Mac host, where CoreBluetooth, Network, and CocoaMQTT are all available. UIKit-only code
  (the background flush, §5.7) sits behind `#if canImport(UIKit)`. Linux is not supported and gets no
  guards.
- **CI (GitHub Actions, macOS runners):**
  - On every push and PR: `swift build`; `swift test`; `xcodebuild test` on an iOS Simulator
    destination, so the iOS-only paths compile and run; `swift package
    diagnose-api-breaking-changes <last tag>`; and a hash check of the conformance fixtures.
  - The demo app is built with `xcodebuild`.
  - On a `v*` tag: run the same checks, then create a GitHub Release. Swift packages are consumed by tag,
    so there is nothing to upload.
- Hardware tests (§8.2) run on the dev MacBook's attached iPhone; macOS runners cannot test BLE.

## 9. Later phases: managed gateway and background

The managed layer is ported after the React Native milestone, as `ManagedGateway`, `ManagedPlatform`,
and `SpotflowScanner` on a `CBCentralManager` owned by the library. iOS changes these parts:

- **Discovery:** scan with the service UUID filter. In the background, iOS only allows filtered scans
  and coalesces duplicates. The scan-mode switching and 25-minute restart Android needs don't apply.
- **Reconnect:** a pending `connect()` with no timeout plays the role of Android's `autoConnect`. The
  10-minute release exists to free Android's GATT client slots and becomes unnecessary; it stays as an
  option.
- **There is no foreground service.** Background operation uses `UIBackgroundModes: bluetooth-central`
  plus state preservation and restoration (`CBCentralManagerOptionRestoreIdentifierKey`,
  `willRestoreState`). iOS wakes the app for BLE events. In those windows, the gateway buffers and
  drains under `beginBackgroundTask`. The MQTT connection can't be kept alive while the app is
  suspended; it reconnects whenever the app is woken. This is best effort, and the docs must say
  plainly that it doesn't match Android's always-on service.
- **Supervision-timeout guard:** iOS has no API for connection priority, so the guard is dropped.

## 10. Delivery plan

| Phase | Scope | Done when |
| --- | --- | --- |
The first release is phases 0–2 (D6). Phases 3 and 4 follow later.

| Phase | Scope | Done when |
| --- | --- | --- |
| 0 | `Package.swift` platforms (§8.4); CI on macOS runners; conformance fixtures; the platform team records the resend behavior as a contract (D1). | CI is green on an empty skeleton; fixtures pass in both repositories. |
| 1 | The Swift core: protocol, transport, cloud (`MqttUplink` over CocoaMQTT), buffer, sessions, device keys, OTA, diagnostics. `PeripheralBridge`, plus a small SwiftUI demo for attach mode. | Ported suites green. The demo relays a TI CC2340 to the staging broker and passes the hardware checklist (§8.2). |
| 2 | Create `gateway-react-native` and move the packages there with npm publishing (§6.5). Then the React Native iOS module, the JS changes, and the driver changes (§6.4 rows 3–5). | Android packages publish from the new repository unchanged. SimpleLink Connect relays on iOS with `{ ingestKeySource: 'device', otaEnabled: false }`. |
| 3 (later) | `ManagedGateway`, background mode, state restoration. | A demo app relays with the screen locked, as described in §9. |
| 4 (later) | OTA through React Native on iOS, once a `react-native-ble-manager` release includes PR #1462. | An OTA update completes and an interrupted one resumes, from SimpleLink Connect. |

The repository move in phase 2 can start earlier, in parallel with phase 1. It does not depend on any
Swift code.

Rough size: about 6,500 lines of Swift in the core, including about 400 for concurrency helpers.
About 6,000 lines of tests. About 700 lines in the React Native iOS module. As an order of magnitude for
one engineer: phase 1 takes 5–7 weeks, phase 2 3–4 weeks including the repository move, and phase 3 3–4
weeks. The port of the virtual-time tests is the most uncertain part.

## 11. Risks and open questions

Risks:

1. **Relying on the cloud's resend** instead of manual acks (§5.6). If the platform stopped resending
   desired configuration on connect, or OTA on subscribe, iOS would lose C2D messages whenever the app
   dies with one pending. Mitigation: confirm the behavior as a contract with the platform team, and keep
   a staging test that checks it.
2. **CocoaMQTT behavior** (retry timer, storage, reason codes). Mitigation: the ported `ScriptedBroker`
   suite pins what we depend on, so an upgrade that changes it fails CI. Only `MqttUplink` imports the
   library.
3. **Moving the npm packages to a new repository** breaks trusted publishing until npm is reconfigured,
   and can strand in-flight alphas. Mitigation: move between releases, publish one alpha from the new
   repository before removing the old publishers.
4. **OTA through React Native depends on PR #1462 being released.** If it stalls, the fallback is a fork
   or a `patch-package` patch with the PR's change at that point, not before.
5. **Pairing alert versus the 10 s timeout** (§5.5). This needs measuring on hardware.
6. **Ordering under Swift concurrency** (§5.3). Mitigation: synchronous enqueue APIs, and tests that
   check wire order and call order.
7. **Behavior drifting apart** between Kotlin and Swift. Mitigation: §8.3.

Open questions:

1. **Parity process** (§8.3): shared fixtures and the Android README as the spec. This needs the
   Android maintainers' agreement.
2. **Name of the new React Native repository**; `gateway-react-native` is a placeholder.
3. **Setup-read timeout on iOS:** 35 s, or a separate pairing allowance. To be settled on hardware.
4. **Adding `pairingLost` to the shared native-module spec** (§6.3). It touches the Android module too;
   decide in phase 2.
