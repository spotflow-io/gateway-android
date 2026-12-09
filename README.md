# Spotflow mobile gateway

Libraries that turn a phone app into a **Spotflow BLE gateway**: they relay the diagnostics of devices
running the [Spotflow Device SDK](https://github.com/spotflow-io/device-sdk) with the BLE transport (logs,
metrics, core dumps, configuration and OTA updates) to the Spotflow cloud over MQTT.

| Directory | What | Distributed as |
| --- | --- | --- |
| [`android/`](android/README.md) | The Android library (Kotlin) and a demo app. | AAR and Maven repository on each [GitHub Release](https://github.com/spotflow-io/mobile-gateway/releases) |
| [`ios/`](ios/README.md) | The iOS library (Swift) and a demo app. | Swift package: `https://github.com/spotflow-io/mobile-gateway` (the manifest, `Package.swift`, is at the root) |
| [`react-native/`](react-native/README.md) | The gateway as a React Native module for Android and iOS, and its `react-native-ble-manager` driver. | npm: `@spotflow/react-native-ble-gateway`, `@spotflow/react-native-ble-gateway-ble-manager` |

The React Native module compiles the Android and iOS libraries from their sources in this repository.
[`docs/ble-adapter-design.md`](docs/ble-adapter-design.md) describes how the gateway works over BLE
connections an app already holds, and [`ios/docs/design.md`](ios/docs/design.md) how the iOS library maps
to the Android one.

## Releases

- **`v*` tags** release the Android and iOS libraries together, with one version (`spotflowVersion` in
  `android/gradle.properties`): the AAR on the GitHub Release, and the Swift package, which Swift Package
  Manager resolves from the tag. See [`android/README.md`](android/README.md#building).
- **`react-native-v*` tags** release the npm packages, which have versions of their own. See
  [`react-native/README.md`](react-native/README.md#publishing).

[CHANGELOG.md](CHANGELOG.md) lists the changes of both.

## License

[Business Source License 1.1](LICENSE.md), on the same terms as the Spotflow Device SDK.
