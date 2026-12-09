# Spotflow mobile gateway

Libraries that turn a phone app into a **Spotflow BLE gateway**: they relay the diagnostics of devices
running the [Spotflow Device SDK](https://github.com/spotflow-io/device-sdk) with the BLE transport (logs,
metrics, core dumps, configuration and OTA updates) to the Spotflow cloud over MQTT.

| Directory | What | Distributed as |
| --- | --- | --- |
| [`android/`](android/README.md) | The Android library (Kotlin) and a demo app. | AAR and Maven repository on each [GitHub Release](https://github.com/spotflow-io/mobile-gateway/releases) |
| [`react-native/`](react-native/README.md) | The gateway as a React Native module, and its `react-native-ble-manager` driver. | npm: `@spotflow/react-native-ble-gateway`, `@spotflow/react-native-ble-gateway-ble-manager` |

[`docs/ble-adapter-design.md`](docs/ble-adapter-design.md) describes how the gateway works over BLE
connections an app already holds.

## License

[Business Source License 1.1](LICENSE.md), on the same terms as the Spotflow Device SDK.
