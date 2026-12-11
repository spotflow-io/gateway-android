# React Native packages

- [`@spotflow/react-native-ble-gateway`](packages/ble-gateway): the gateway as a React Native module
  (Android and iOS). The native module compiles the gateway from this repository's sources (`android/` and
  `ios/`) and implements `BleLink` by forwarding each GATT operation to a JS driver.
- [`@spotflow/react-native-ble-gateway-ble-manager`](packages/ble-gateway-ble-manager): the driver for
  `react-native-ble-manager`, as used by SimpleLink Connect.

## Development

Needs Node 22.18 or newer and the pnpm version pinned in `package.json`. Bundling the gateway also needs
JDK 17 and the Android SDK. CI installs from `pnpm-lock.yaml` without running dependency scripts.
The workspace applies the platform frontend's one-week release delay and trust downgrade checks.

```sh
pnpm install --frozen-lockfile --ignore-scripts --ignore-pnpmfile
pnpm typecheck      # checks both workspaces
pnpm test           # runs the TypeScript sources with Node's test runner
pnpm build          # builds lib/ in both packages
pnpm bundle-android # copies the gateway into packages/ble-gateway/android/gateway
pnpm bundle-ios     # copies the Swift gateway into packages/ble-gateway/ios/gateway
```

`pnpm bundle-android` copies the gateway's Kotlin sources and consumer ProGuard rules into the module,
and writes `dependencies.gradle` with the dependencies its published POM declares. `pnpm bundle-ios` copies
the Swift gateway's sources from `ios/` into `ios/gateway`, which the pod compiles together with the
module. `pnpm pack` in `packages/ble-gateway` bundles both gateways and builds `lib/` first.

To try unpublished packages, run `bash scripts/pack-release.sh <destination>`, then install the two
tarballs in the app with `pnpm add <bridge.tgz> <driver.tgz>` and rebuild it.

The iOS module likewise builds only inside an app. On a Mac, `bash scripts/build-ios-app.sh <new-directory>`
packs both packages, installs them in a new React Native app and builds it for the iOS Simulator, as CI does.

The Kotlin module (`packages/ble-gateway/android`) builds only inside a React Native app, which
provides the React Native Gradle plugin and codegen. Its unit tests run there too, for example:

```sh
./gradlew :spotflow_react-native-ble-gateway:testDebugUnitTest   # in the app's android/ directory
```

## Publishing

The gateway's Kotlin and Swift sources ship inside `@spotflow/react-native-ble-gateway`, and the app compiles
them with the module. Their dependencies come from Maven Central and Google on Android and from CocoaPods on
iOS, so apps such as SimpleLink Connect install both packages from npm and need no other repository for the
gateway.

GitHub Actions stages both packages with [npm trusted publishing](https://docs.npmjs.com/trusted-publishers/),
without npm tokens. The staging jobs upload tarballs built and tested by CI without running package
code or scripts. The versions go live only after an npm maintainer reviews and approves them with 2FA.

|                 | Alpha                                         | Stable                                         |
| --------------- | --------------------------------------------- | ---------------------------------------------- |
| Built by        | CI, for same-repository pull requests         | `release-npm.yml`, for a `react-native-v*` tag |
| Staged by       | **Stage npm alpha**, run from `main`          | `release-npm.yml`, automatically               |
| npm dist-tag    | `alpha`                                       | `latest`                                       |
| Version         | `0.1.0-alpha.<pr>.<ci-run>.<attempt>`         | `0.1.0`                                        |

For either workflow, open **Staged Packages** on npmjs.com after CI succeeds and approve the bridge
(`@spotflow/react-native-ble-gateway`) before the BLE Manager driver. Alternatively, use the stage IDs
from the job log with `pnpm stage view <stage-id>` and `pnpm stage approve <stage-id>`.

### Alphas

1. Open a pull request into `main` from a branch of this repository and wait for CI to pass. Fork PRs
   can't get alphas: push their reviewed commits to a branch here first.
2. Review the PR commit, then run **Actions → Stage npm alpha → Run workflow** on `main` with the PR
   number and full SHA of the commit you reviewed. For example, for PR #8:

   ```sh
   gh workflow run publish-alpha.yml --repo spotflow-io/mobile-gateway --ref main \
     -f pr=8 -f head_sha='<reviewed-commit-sha>'
   ```

   Preflight stops if the current PR head doesn't match the supplied SHA. Its summary records the
   commit, CI run, artifact ID, and SHA-256 digest before the staging job starts. The staging
   job uses that specific artifact even if the PR moves or another CI run finishes later. The final
   summary has the `pnpm add` command to run after approval. In apps, pin the exact versions, not the
   `alpha` tag.

Every CI run has its own version (for example `0.1.0-alpha.8.57.1`). The driver's peer dependency pins
the exact bridge alpha. To publish a newer alpha, push to the PR or re-run all jobs in its CI workflow. Versions can't be published twice.

### Stable releases

The npm packages have versions of their own, apart from the native libraries' `v*` releases.

1. Bump the npm package versions in their manifests when their contents change, including a change of
   the native gateways they bundle, and refresh the lockfile (`pnpm install --lockfile-only
   --ignore-scripts --ignore-pnpmfile`). The driver's workspace peer range is converted to a registry
   semver range when packed.
2. Merge, then tag the merged commit `react-native-v<version>`, with the version in
   `packages/ble-gateway/package.json`. `release-npm.yml` tests and packs both packages, attaches the
   tarballs to a GitHub Release, and stages them on npm with the `latest` dist-tag.

If only one upload succeeds, check **Staged Packages** before retrying. Don't restage a version that's
already staged or live. A maintainer can stage just the missing tarball from the GitHub Release with
`pnpm stage publish <tarball> --tag latest --access public --ignore-scripts --no-git-checks`.

### One-time setup

1. **GitHub** (a repository admin): protect `main` (required reviews) and the `v*` and `react-native-v*`
   tags (restricted creation, no updates or deletions). Create two environments, before anything uses them: a workflow
   that names a missing environment creates it without these rules.
   - `npm-alpha`, with deployment branches limited to `main`;
   - `npm-release`, with deployment tags limited to `react-native-v*`.
   These environments restrict which Git refs can reach each job, not which versions or dist-tags
   npm accepts. One shared environment would have to admit both kinds of refs.

2. **npm** (an `@spotflow` owner): in each package's **Settings → Trusted publishing**, add two GitHub
   Actions publishers for `spotflow-io/mobile-gateway`: workflow `publish-alpha.yml` with environment
   `npm-alpha`, and workflow `release-npm.yml` with environment `npm-release`. Leave **Allow npm publish**
   and **Allow npm dist-tag** off; the workflows only need `npm stage publish`. Set up each publisher
   shortly before its first run so it can be validated within npm's two-day window. Remove the
   publishers for `spotflow-io/gateway-android`, the repository's name until December 2026, and its
   `release.yml`.
3. **npm**: once both publishers have worked, set each package's **Publishing access** to require 2FA
   and disallow tokens.
