# Spotflow iOS BLE Gateway

A reusable iOS library (Swift, distributed as a Swift package) that turns an iOS app into a **Spotflow BLE
gateway**: it connects to devices running the [Spotflow Device SDK](https://github.com/spotflow-io/device-sdk)
with the BLE transport enabled and relays their diagnostics (logs, metrics, core dumps, configuration) to the
Spotflow cloud over MQTT, buffering them through network outages. It speaks version 1.1 of the Spotflow BLE
protocol, over-the-air (OTA) firmware updates included.

It is the iOS counterpart of the [Android BLE gateway](../android/README.md), with the
same model and the same behavior; [docs/design.md](docs/design.md) explains how one maps to the other and where
iOS differs.

## Status

Phase 1 of the [design](docs/design.md#10-delivery-plan): the gateway core and attach mode (`SpotflowGateway`,
`PeripheralBridge`), with a demo app. The managed gateway (the library scans and connects by itself) and
background relaying are later phases.

Verified on hardware: the demo app on an iPhone 7 (iOS 15.8) relays a TI CC35xx board running the Device SDK
BLE sample, in device-key mode, to Spotflow's production broker.

## Adding the library

Requires iOS 15.1 or newer. In Xcode, add the package `https://github.com/spotflow-io/mobile-gateway`, or in
`Package.swift`:

```swift
.package(url: "https://github.com/spotflow-io/mobile-gateway", from: "0.5.0"),
// target dependency:
.product(name: "SpotflowBleGateway", package: "mobile-gateway"),
```

The repository's `v*` tags version the Android and iOS libraries together; 0.5.0 is the first with iOS. The
package manifest is at the root of the repository, the sources in `ios/`.

Its only dependency is [CocoaMQTT](https://github.com/emqx/CocoaMQTT). The app declares
`NSBluetoothAlwaysUsageDescription` for its own Bluetooth use; the library needs nothing more.

## Quick start

The host app owns its BLE connections: scanning, connecting, pairing and reconnecting. It hands each
connection of a Spotflow device to the gateway, which speaks the Spotflow protocol over it and relays the
device to the cloud.

```swift
import SpotflowBleGateway

let gateway = try SpotflowGateway(credentials: StaticIngestKey("<ingest-key>"))
// or: try SpotflowGateway.usingDeviceIngestKeys(), to read each device's key over GATT

// Once a peripheral is connected and its Spotflow service (GattProfile.service) is discovered:
let bridge = PeripheralBridge(peripheral: peripheral, delegate: self, queue: centralQueue)
let attachment = try gateway.attach(bridge.link())
for await state in attachment.stateUpdates { print(state) }   // starting, ready(deviceID:), ended(_)

// In the CBCentralManagerDelegate:
func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
    bridges[peripheral.identifier]?.peripheralDidDisconnect(error: error)  // the attachment ends DISCONNECTED
}

func centralManagerDidUpdateState(_ central: CBCentralManager) {
    // iOS usually reports no disconnect when Bluetooth turns off: anything but .poweredOn drops the links.
    for bridge in bridges.values { bridge.centralDidUpdateState(central.state) }
}
```

- **One link is one connection.** When it drops, the attachment ends (`.disconnected`); attach a fresh
  `bridge.link()` after reconnecting. Buffered data keeps uploading in the meantime. Forward both the
  disconnect and the central's state to the bridge: a bridge that misses Bluetooth turning off keeps its
  operations pending, and the attachments of the next connection wait behind them until they time out.
- **How an attachment ends:** `.detached` (`attachment.detach()` or `gateway.shutdown()`), `.replaced` (the same
  peripheral was attached again), `.disconnected`, or `.failed` with a `DeviceError`: `pairingRequired` when the
  device needs an encrypted link (iOS shows its pairing alert on the first encrypted read; after a device reset,
  forget the device in Settings › Bluetooth), `authRejected`, `duplicateDevice`, `deviceIngestKey`, `bluetooth`.
- **Own BLE library?** Implement `BleLink` over it instead of using `PeripheralBridge`: reads, writes without
  response (flow-controlled, never split), enabling and disabling notifications, and the disconnect, also when
  Bluetooth turns off. Its contract is documented on the protocol.
- **Diagnostics:** `gateway.diagnosticsSnapshot()` reports each device's relay and cloud state, message counters,
  OTA progress, and the buffer usage, from memory only.
- **Options:** `GatewayOptions` sets the broker endpoint, the RAM (1 MiB) and flash (49 MiB) buffer sizes, OTA,
  the largest OTA artifact (32 MiB), and the storage directory.
- **Logging:** to the unified log, subsystem `io.spotflow.ble`; see `SpotflowLog`. Ingest keys, URLs and OTA
  secrets are never logged. CocoaMQTT's own log is process-wide: at its debug level it prints every CONNECT
  packet, ingest key included, so leave it at its default level (warnings) in builds you ship.

Where iOS differs from Android:

- Peripherals are identified by `CBPeripheral.identifier` (`peripheralID`), not a MAC address.
- MQTT uses a clean session, and desired configuration and OTA commands are acknowledged to the broker on
  arrival; the cloud resends them on the next connection or subscription (design decision D1).
- When the app moves to the background, what is buffered in RAM is written to flash: iOS may terminate a
  suspended app without warning.

## Demo app

`Examples/GatewayDemo` scans for Spotflow devices, relays the ones you tap, and shows their state. Generate its
Xcode project with [XcodeGen](https://github.com/yonaskolb/XcodeGen), then run it on an iPhone:

```sh
cd ios/Examples/GatewayDemo
DEVELOPMENT_TEAM=<your team ID> xcodegen generate
open GatewayDemo.xcodeproj
```

## Development

Builds, tests and debugging run on macOS (the package also builds for macOS so that `swift test` runs on the
Mac); CI uses GitHub's macOS runners. Run these from the repository root, where `Package.swift` is:

```sh
swift build
swift test --no-parallel
xcodebuild test -scheme SpotflowBleGateway -destination 'platform=iOS Simulator,name=iPhone 16'
```

The tests port the Android library's suites, against fake links, uplinks, a manual clock and a scripted MQTT
broker. `SPOTFLOW_BROKER_TESTS=1 swift test` also checks TLS and MQTT against Spotflow's production broker.

Xcode 27 runs apps only on iOS 17 and newer. To try the demo on an older iPhone (the library supports iOS 15.1),
build it with Xcode 26's command-line tools (`DEVELOPER_DIR=/Applications/Xcode-26.app/Contents/Developer`), which
work on macOS 27 even though the Xcode 26 app does not open there, and install it with a device tool such as
`pymobiledevice3 apps install`.

## License

[Business Source License 1.1](../LICENSE.md), on the same terms as the Spotflow Device SDK and the Android gateway.
