# @spotflow/react-native-ble-gateway-ble-manager

A [`react-native-ble-manager`](https://github.com/innoveit/react-native-ble-manager) driver for
[`@spotflow/react-native-ble-gateway`](../ble-gateway): relays Spotflow devices over the connections
the app already holds through `BleManager`, without a second connection and without patching the
library. Android and iOS.

## Install

```sh
pnpm add @spotflow/react-native-ble-gateway @spotflow/react-native-ble-gateway-ble-manager
```

Requires `react-native-ble-manager` 12.6.1 or newer. Earlier versions log every written value at debug
level, and the gateway writes OTA commands that carry download secrets. Do not start `BleManager` with
`logLevel: 'verbose'` (or the deprecated `debug: true`) in production, for the same reason.

Then set up Android and iOS as the [gateway package](../ble-gateway/README.md#android-setup) describes.

## Usage

The gateway runs on Android and iOS, so the app checks the platform itself before using it:

```ts
import { Platform } from 'react-native';
import BleManager from 'react-native-ble-manager';
import { createGateway, isSupported } from '@spotflow/react-native-ble-gateway';
import { bleManagerLink, hasSpotflowService } from '@spotflow/react-native-ble-gateway-ble-manager';

const spotflow = isSupported;

// When the app starts: creating the gateway early lets it upload data buffered by an earlier run.
if (spotflow) createGateway().catch((error) => console.error('Spotflow gateway unavailable', error));

// Where the app connects to a peripheral it found (see "Peripheral IDs" below):
async function connect(peripheralId: string) {
  await BleManager.connect(peripheralId);
  const peripheral = await BleManager.retrieveServices(peripheralId);
  // iOS negotiates the MTU itself, and `requestMTU` rejects there: ask for the write length instead.
  const mtu = Platform.OS === 'ios'
    ? (await BleManager.getMaximumWriteValueLengthForWithoutResponse(peripheralId)) + 3
    : await BleManager.requestMTU(peripheralId, 247);

  if (spotflow && hasSpotflowService(peripheral)) {
    const gateway = await createGateway(); // same options: the gateway created at start
    const link = bleManagerLink(peripheralId, { mtu });
    const attachment = await gateway.attach(link);
    attachment.ended.then((end) => console.log('Spotflow relay ended', end.reason, end.error?.kind));
  }
}
```

- `createGateway()` returns the running gateway whenever it is called with the same options, so the app
  can call it where it needs the gateway rather than pass one around. It rejects with `E_NOT_LINKED` if
  the native module is not in the build: rebuild the app after installing the package. An app that
  builds both with and without the module adds its own build flag to `spotflow`.
- Create the link once the peripheral is connected, its services are retrieved, and the MTU exchange has
  finished. Report a later exchange with `link.setMtu(mtu)`.
- A link serves one connection. The driver notices the disconnect from `BleManager`'s events and the
  attachment ends `DISCONNECTED`; after reconnecting, create and attach a new link.
- By default, the device must expose its ingest key over GATT. Use encrypted, paired links. To use an
  app-supplied key instead, pass `{ ingestKeySource: 'gateway', ingestKey }` to `createGateway`.
- To select devices by ID, call `readDeviceId(link)` before attaching.
- The app's own operations keep working on the same connection. Keep each one short: the time a gateway
  operation waits behind them counts towards its 10 s budget.

### Peripheral IDs

`peripheralId` is the ID `react-native-ble-manager` gives a peripheral, the same one the app passes to
`BleManager.connect`. The app gets it wherever it finds the peripheral: from `Peripheral.id` in a scan
(`onDiscoverPeripheral`, `getDiscoveredPeripherals()`), or from `getConnectedPeripherals()` or
`getBondedPeripherals()`:

```ts
import { GattProfile } from '@spotflow/react-native-ble-gateway';

const discovery = BleManager.onDiscoverPeripheral((peripheral) => addToDeviceList(peripheral.id, peripheral.name));
await BleManager.scan({ serviceUUIDs: [GattProfile.SERVICE], seconds: 5 });
// later: discovery.remove();
```

- The link reports the ID, upper-cased, as its `peripheralId`, and the gateway uses that to tell
  peripherals apart: attaching the same peripheral again replaces the earlier attachment, and
  diagnostics list devices by it. Pass the ID as the library gave it.
- On Android the ID is the peripheral's Bluetooth address, e.g. `C4:BE:84:12:34:56`. The gateway
  rejects a link whose `peripheralId` is not a Bluetooth address.
- On iOS the ID is the peripheral's CoreBluetooth identifier, a UUID such as
  `5C1E2A07-0F2B-4C8E-9A1D-3F6B2E8C4D10`. iOS assigns it, and it differs between phones; iOS doesn't
  expose Bluetooth addresses. The gateway rejects a link whose `peripheralId` is not a UUID.
- It is not the Spotflow device ID, which the device reports over GATT: read that with
  `readDeviceId(link)` to choose which devices to relay, before attaching.
- Filtering the scan by `GattProfile.SERVICE` finds only peripherals that advertise the Spotflow
  service. One that doesn't may still have it, so an app that scans more broadly checks
  `hasSpotflowService()` after `retrieveServices` instead.

### How it maps to the library

- Reads use `BleManager.read`.
- Each frame is one `writeWithoutResponse` call, with `maxByteSize` set to the frame's length so the
  library never splits it. The library resolves those calls once the writes are queued, so the driver
  follows them with `readRSSI` as a queue fence and reports the write done when the fence completes. The
  RSSI value is not used.
- Notifications use `startNotification` and `stopNotification`, which resolve after the CCCD write, and
  the `onDidUpdateValueForCharacteristic` event, filtered to the link's peripheral and characteristic.
  `startNotificationWithBuffer` is not used: it concatenates values, which breaks framing.
- The library drops queued operations on a disconnect without settling them; the driver fails them
  after reporting the disconnect. It also treats a "not connected" failure, and the failure of an
  operation interrupted by the app's own `BleManager.disconnect()`, as a disconnect.
- `bleManagerLink()` uses one driver for the app's `BleManager`. An app that builds its own with
  `new BleManagerDriver(BleManager)` calls `driver.dispose()` when it is done with it: its links end as
  if disconnected, and the BLE connections stay up.
- GATT statuses are parsed from the library's error messages on Android (`status=5`) and taken from
  CoreBluetooth's ATT errors on iOS (`{ domain: 'CBATTErrorDomain', code }`), so the gateway can tell
  the user to pair a device that requires encryption. iOS's `{ domain: 'CBErrorDomain', code: 14 }`
  (the device removed its pairing information) sets `pairingLost`, so the gateway can tell the user to
  forget the device in Settings › Bluetooth.
- On iOS, the library can report a failed CCCD write as done; the driver also watches
  `onDidUpdateNotificationStateFor`, which carries the failure, and rejects the enable call. iOS fails the
  operations pending on a disconnect with "Peripheral did disconnect", which the driver treats as the
  disconnect.

## SimpleLink Connect

To relay devices from SimpleLink Connect (Expo 54, React Native 0.81, new architecture):

1. Install both packages, with `react-native-ble-manager` 12.6.1 or newer (earlier versions log written
   values).
2. Add to `android/gradle.properties`, each on its own line (the file has no trailing newline):

   ```properties
   android.minSdkVersion=26
   android.packagingOptions.excludes=META-INF/INDEX.LIST,META-INF/DEPENDENCIES
   android.packagingOptions.pickFirsts=META-INF/io.netty.versions.properties,META-INF/native-image/**
   ```

   This raises the app's minimum Android version from 7.0 to 8.0.
3. The module is autolinked into every Android build; no build flag is needed. The app offers the relay
   on `Platform.OS === 'android'` only, as a **Settings → Spotflow Gateway** switch that is off by
   default. It creates the gateway (`createGateway({ ingestKeySource: 'device', otaEnabled: false })`)
   once the switch is on and the app is in the foreground, and shuts it down when the switch is turned
   off or the app goes to the background; the BLE connections stay up either way.
4. Relay a device once its screen has connected and retrieved services, if `hasSpotflowService()` says
   it has the Spotflow service and the phone is bonded with it: device-key mode reads the ingest key
   over GATT, which the firmware must protect with encryption. Pass the MTU the app negotiated, and call
   `link.setMtu()` after `handleRequestMTU` exchanges a new one. A `RelaySession` per connection starts
   and stops the attachment.
5. Stop the session when the user disconnects. After every reconnect, create a new link and session.

On iOS:

1. Add `pod 'MqttCocoaAsyncSocket', :modular_headers => true` to the target in `ios/Podfile`, then run
   `pod install`. The app's Bluetooth usage description already covers the gateway.
2. Offer the relay where `isSupported` says the gateway runs, instead of on Android only.
3. Skip the bond check: iOS has no bond list (`getBondedPeripherals` rejects), and reading the encrypted
   Ingest Key makes iOS show its own pairing prompt. An attachment that ends `PAIRING_REQUIRED` was
   declined or lost its pairing. iOS asks again only on a new connection, so attaching again over the
   same one fails the same way: tell the user to reconnect and pair, and to forget the device in
   Settings › Bluetooth first if iOS doesn't ask. A device that was reset fails `BleManager.connect()`
   itself with `{ domain: 'CBErrorDomain', code: 14 }`: the user forgets it, then connects again.
4. iOS negotiates the MTU itself and `requestMTU` rejects: pass
   `getMaximumWriteValueLengthForWithoutResponse(id) + 3` as the MTU instead.
