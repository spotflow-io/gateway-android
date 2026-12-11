# @spotflow/react-native-ble-gateway

Relays Spotflow BLE devices to the Spotflow cloud from a React Native app that already owns the BLE
connections, such as SimpleLink Connect, on Android and iOS.

The Spotflow protocol, MQTT, store-and-forward buffering and OTA run in the native gateway, compiled from
the sources this package ships: Kotlin on Android (`io.spotflow:spotflow-ble-gateway`), Swift on iOS
(`SpotflowBleGateway`). The app keeps scanning, connecting, pairing, MTU negotiation and reconnecting; a
small JS driver performs the gateway's GATT operations through the app's BLE library. For
`react-native-ble-manager`, use [`@spotflow/react-native-ble-gateway-ble-manager`](../ble-gateway-ble-manager).

## Requirements

- React Native 0.81 or newer, with the new architecture.
- Android `minSdk` 26 or higher; iOS 15.1 or higher.
- The gateway's MQTT client brings Netty jars with colliding `META-INF` entries, which the app must
  exclude when packaging (see below).

## Android setup

In an Expo or React Native app whose `android/app/build.gradle` reads packaging options from
`gradle.properties` (the Expo template does), add to `android/gradle.properties`:

```properties
android.minSdkVersion=26
android.packagingOptions.excludes=META-INF/INDEX.LIST,META-INF/DEPENDENCIES
android.packagingOptions.pickFirsts=META-INF/io.netty.versions.properties,META-INF/native-image/**
```

Otherwise, set `minSdkVersion = 26` in `android/build.gradle` and add to `android/app/build.gradle`:

```groovy
android {
    packagingOptions {
        resources {
            excludes += ["META-INF/INDEX.LIST", "META-INF/DEPENDENCIES"]
            pickFirsts += ["META-INF/io.netty.versions.properties", "META-INF/native-image/**"]
        }
    }
}
```

Apps generated with `expo prebuild` set the same values with `expo-build-properties`
(`android.minSdkVersion`, `android.packagingOptions`). The gateway's dependencies come from Maven Central
and Google, which React Native apps already use, so the app adds no Maven repository. Don't also add
`io.spotflow:spotflow-ble-gateway` to the app: the module already contains it, and the classes would
clash. The module needs no permissions beyond the app's BLE permissions, `INTERNET` and
`ACCESS_NETWORK_STATE` (the last two come with it). It leaves the app's manifest — and what other
libraries declare in theirs — alone, and doesn't declare the gateway's foreground service, which it
never starts.

## iOS setup

The module is a CocoaPods pod (`SpotflowReactNativeBleGateway`), autolinked like any other. It compiles
the Swift gateway (`SpotflowBleGateway`, from the sources this package ships) together with the module, and
depends on [CocoaMQTT](https://github.com/emqx/CocoaMQTT) 2.4.

CocoaMQTT needs `MqttCocoaAsyncSocket`, which defines no module. An app that links its pods statically
(the default, and Expo's unless `ios.useFrameworks` is set) declares it with modular headers in
`ios/Podfile`, inside its target:

```ruby
pod 'MqttCocoaAsyncSocket', :modular_headers => true
```

then runs `pod install`. The app declares `NSBluetoothAlwaysUsageDescription` for its own Bluetooth use;
the module needs nothing more. It runs while the app is in the foreground. When the app goes to the
background, the gateway writes what is buffered in RAM to flash, and uploads it after a restart.

## Usage

```ts
import { createGateway, isSupported, readDeviceId } from '@spotflow/react-native-ble-gateway';
import { bleManagerLink } from '@spotflow/react-native-ble-gateway-ble-manager';

// The gateway runs on Android and iOS: the app decides whether to use it.
const spotflow = isSupported;

// When the app starts, so data buffered by an earlier run starts uploading.
// The default reads each device's ingest key over GATT.
if (spotflow) createGateway().catch((error) => console.error('Spotflow gateway unavailable', error));

// Once the app has connected to a peripheral, retrieved its services and negotiated the MTU.
// `peripheralId` is the app's BLE library's ID for it: on Android, its Bluetooth address; on iOS, its
// CoreBluetooth identifier.
async function relay(peripheralId: string, mtu: number) {
  if (!spotflow) return;
  const gateway = await createGateway(); // same options: the running gateway
  const link = bleManagerLink(peripheralId, { mtu });
  if (!allowedDeviceIds.has(await readDeviceId(link))) return; // the Spotflow device ID, read over GATT
  const attachment = await gateway.attach(link);
  attachment.onStateChange((state) => console.log('relay', state.type));
  attachment.ended.then((end) => console.log('relay ended', end.reason, end.error?.message));
}
```

- `createGateway()` returns the running gateway whenever it is called with the same options, so the app
  can call it where it needs the gateway. It rejects with an error whose `code` is
  `E_UNSUPPORTED_PLATFORM` off Android and iOS, and `E_NOT_LINKED` if the native module is not in the
  build (rebuild the app after installing the package). An app that builds both with and without the
  module adds its own build flag to the check. The exported `GatewayErrorCode` type lists
  every `code` the gateway's functions reject with, and when.
- A link's `peripheralId` is the peripheral's ID, upper case: its Bluetooth address on Android, its
  CoreBluetooth identifier on iOS — for `react-native-ble-manager`, the ID it hands out (see the
  [driver's README](../ble-gateway-ble-manager#peripheral-ids)). The gateway tells peripherals apart by
  it: attachments and diagnostics report it as their `peripheralId` too. The Spotflow device ID is
  something else: the device reports it over GATT, and `readDeviceId(link)` reads it.
- `attach()` resolves when the relay has started, not when it is ready. `attachment.state` goes from
  `starting` to `ready` (the gateway can receive and buffer the device's messages, even while MQTT is
  disconnected) to `ended`.
- An attachment ends `DISCONNECTED` when the link drops. After the app reconnects, attach a **new** link.
  Buffered data keeps uploading in the meantime.
- An attachment that ends `FAILED` says why in `end.error`: its `kind` — e.g. `PAIRING_REQUIRED` when the
  device needs an encrypted link, so the app can ask the user to pair — and `gattStatus`, the Bluetooth
  stack's status where there was one (on iOS, the ATT error code). Show `message`, don't parse it.
- `attachment.detach()` stops relaying and turns the device's notifications off; the BLE link stays up.
- Attaching the same peripheral again replaces its attachment (`REPLACED`).
- `gateway.diagnosticsSnapshot()` reports each device's relay and cloud state, message counters, OTA
  progress, and the buffer usage. It reads memory only, so polling it about once a second is fine.
- The reported device ID is not proof of identity; protect the link with pairing.

### Ingest keys

`createGateway()` (or `{ ingestKeySource: 'device' }`) reads the device's optional Ingest Key
characteristic once per attachment, before starting its stream. If the key is missing, unreadable or
invalid, the attachment ends with `DEVICE_INGEST_KEY`. Pair with trusted devices and keep BLE encryption
enabled. The key is not returned to the app or stored on disk, but its raw GATT bytes pass through the
JS driver, so don't log or record driver traffic.

For devices that don't provide a key, explicitly configure one for the gateway:

```ts
const gateway = await createGateway({ ingestKeySource: 'gateway', ingestKey });
```

In this mode the gateway never reads the key characteristic. `createGateway({ ingestKey })` is rejected;
add `ingestKeySource: 'gateway'` when migrating. Neither mode falls back to the other.

### Lifecycle

Use `new RelaySession(link)` to coordinate repeated starts and stops on a live connection.
`session.start(gateway)` shares the result of repeated starts with the same gateway handle (every
`createGateway()` call returns the same handle while its gateway runs) and returns
a read-only attachment view (`state`, `onStateChange()`, `ended`), or `undefined` if cancelled before it
returns. `session.stop()` detaches and waits for cleanup without disconnecting BLE. A new start can queue
behind that cleanup. Use a new session and link after reconnecting.

Read `session.phase` or subscribe with `session.onPhaseChange(listener)` (`idle`, `starting`, `attached`,
`stopping`). If your app offers manual control of the relay's GATT stream, only allow it while the
session is `idle`. `attached` does not mean the attachment is ready or the cloud is connected.
Direct `gateway.attach()` remains available for apps managing their own sessions.

- There is one gateway per process. `createGateway()` with the same options returns the running gateway,
  for example after a JS reload. With different options it shuts the old gateway down first, keeping its
   unsent data in the flash buffer if enabled. The new gateway can only upload data from a compatible queue.
- When the React context is destroyed (a JS reload, for example), every attachment ends `DISCONNECTED`:
  no JS driver is left to serve the links. The app attaches again once it has reconnected.
- `gateway.shutdown()` ends all attachments (`DETACHED`) and stops the gateway.
- A gateway handle stands for the gateway it was created for. Once that one is shut down or replaced
  (`createGateway()` with other options, also from another React context), the handle's `attach()` and
  `diagnosticsSnapshot()` reject and its `shutdown()` does nothing; call `createGateway()` for a handle to
  the current gateway.
- The package does not relay with the screen off or after the process dies. In device-key mode, data in
  flash waits for a device to reattach with the same ID, key and broker endpoint. A rotated key or switch
  to gateway-key mode does not upload that backlog under different credentials.

## Writing a driver

A driver implements `BleLink` (see `src/link.ts`) over the app's BLE library:

- `read`, `writeWithoutResponse`, `enableNotifications` and `disableNotifications` on characteristics
  given by `GattRef` (128-bit, lower-case UUIDs). `read` must return the complete value, including for a
  key longer than one ATT read response.
- The gateway issues one operation per peripheral at a time and waits for it to settle, also when it has
  stopped waiting for it after a timeout. Hand each operation to the library at once.
- `writeWithoutResponse` sends each frame as one write, in order, without splitting it, and resolves
  only once the last frame has reached the stack.
- `enableNotifications` registers the listener before writing the CCCD, and resolves once the CCCD write
  has completed. Deliver values in arrival order, without drops.
- Every operation settles. When the link drops, call the `onDisconnect` listeners first, then reject
  whatever the library will not settle itself.
- Reject with an `Error`; set a numeric `gattStatus` when the stack reported one (for example, 5 when the
  device requires pairing), and `pairingLost: true` when the device no longer accepts the phone's
  pairing (iOS: `CBErrorDomain` code 14).
- Never log values: they can contain ingest keys or OTA download secrets.
