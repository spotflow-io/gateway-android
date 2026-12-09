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

// The pod and the Swift package must agree on the MQTT client: the podspec can't follow the package.
const manifest = readFileSync(join(repoDir, 'Package.swift'), 'utf8');
if (!/CocoaMQTT\.git", from: "2\.4\.\d+"/.test(manifest)) {
  throw new Error('The Swift package no longer depends on CocoaMQTT 2.4: update the podspec');
}

rmSync(target, { recursive: true, force: true });
cpSync(sources, target, { recursive: true });
console.log(`Bundled the iOS gateway's sources into ${target}`);
