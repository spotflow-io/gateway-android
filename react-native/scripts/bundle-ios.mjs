// Copies the Spotflow gateway's Swift sources from ios/ into the React Native package
// (packages/ble-gateway/ios/gateway), which the app compiles together with the module
// (SpotflowReactNativeBleGateway.podspec).
import { cpSync, readFileSync, rmSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const reactNativeDir = join(dirname(fileURLToPath(import.meta.url)), '..');
const repoDir = join(reactNativeDir, '..');
const sources = join(repoDir, 'ios', 'Sources', 'SpotflowBleGateway');
const target = join(reactNativeDir, 'packages', 'ble-gateway', 'ios', 'gateway');

// The pod and the Swift package must allow the same MQTT client versions: the podspec can't follow the
// package. Both take the minimum's patch releases only (`~> x.y.z`, `.upToNextMinor(from: "x.y.z")`).
const manifest = readFileSync(join(repoDir, 'Package.swift'), 'utf8');
const podspec = readFileSync(join(reactNativeDir, 'packages', 'ble-gateway', 'SpotflowReactNativeBleGateway.podspec'), 'utf8');
const packageMinimum = /CocoaMQTT\.git", \.upToNextMinor\(from: "(\d+\.\d+\.\d+)"\)/.exec(manifest)?.[1];
const podMinimum = /s\.dependency 'CocoaMQTT', '~> (\d+\.\d+\.\d+)'/.exec(podspec)?.[1];
if (packageMinimum === undefined || packageMinimum !== podMinimum) {
  throw new Error(
    `CocoaMQTT: the Swift package requires ${packageMinimum ?? 'an unrecognized range'} and the podspec ` +
      `${podMinimum ?? 'an unrecognized range'}: make them the same patch range`,
  );
}

rmSync(target, { recursive: true, force: true });
cpSync(sources, target, { recursive: true });
console.log(`Bundled the iOS gateway's sources into ${target}`);
