#!/usr/bin/env bash
set -euo pipefail

# Builds a new React Native app for the iOS Simulator with both packages installed from the tarballs
# pack-release.sh makes, the way users get them. Nothing else compiles the iOS module: its .mm, the Swift
# bridge and the bundled gateway build as one pod only inside an app, with codegen, autolinking and
# CocoaPods' static linking.
#
# Run after the frozen install, on a Mac with Xcode, Bundler and what pack-release.sh needs (JDK 17 and
# the Android SDK):
#
#   bash scripts/build-ios-app.sh <work-directory>
#
# The work directory must be new or empty. It gets the tarballs (npm/), the app (SpotflowGatewayApp/) and
# its build (DerivedData/, build.log).
work=${1:?Usage: bash scripts/build-ios-app.sh <work-directory>}
mkdir -p "$work"
work=$(cd "$work" && pwd)
if [ -n "$(ls -A "$work")" ]; then
    echo "$work is not empty" >&2
    exit 1
fi
cd "$(dirname "$0")/.."

app=SpotflowGatewayApp
# The versions the workspace builds and tests with, and the CLI that @react-native-community/template
# pins for that React Native version.
react_native_version=$(node -p 'require("./package.json").devDependencies["react-native"]')
ble_manager_version=$(node -p 'require("./package.json").devDependencies["react-native-ble-manager"]')
cli_version=20.0.0

tarball() {
    node -e 'const { name, version } = require(process.argv[1]);
        console.log(name.replace(/^@/, "").replace("/", "-") + "-" + version + ".tgz");' "./packages/$1/package.json"
}
bash scripts/pack-release.sh "$work/npm"
bridge="$work/npm/$(tarball ble-gateway)"
driver="$work/npm/$(tarball ble-gateway-ble-manager)"

cd "$work"
npx --yes "@react-native-community/cli@$cli_version" init "$app" --version "$react_native_version" \
    --pm npm --skip-install --skip-git-init
cd "$app"
# init reports some failures without failing.
[ -f ios/Podfile ] || { echo "init made no app" >&2; exit 1; }
npm install --ignore-scripts --no-audit --no-fund \
    "$bridge" "$driver" "react-native-ble-manager@$ble_manager_version"

# Autolinking and codegen go by package.json, but import both packages too, so the type check and the
# bundle below resolve them as an app's code does.
cat > spotflow.ts <<'EOF'
import * as SpotflowGateway from '@spotflow/react-native-ble-gateway';
import * as SpotflowBleManagerDriver from '@spotflow/react-native-ble-gateway-ble-manager';

export const spotflow = [SpotflowGateway, SpotflowBleManagerDriver];
EOF
echo "import './spotflow';" >> index.js
npx tsc --noEmit
npx react-native bundle --platform ios --dev false --entry-file index.js \
    --bundle-output "$work/main.jsbundle" --assets-dest "$work/bundle-assets"

# What the package's README asks of apps that link pods statically, which is the template's default.
perl -0pi -e "s/^([ \t]*)(config = use_native_modules!\n)/\$1\$2\$1pod 'MqttCocoaAsyncSocket', :modular_headers => true\n/m \
    or die \"no use_native_modules! in the Podfile\n\"" ios/Podfile
# The template's Gemfile pins CocoaPods, and its .bundle/config installs the gems into vendor/bundle.
bundle install
(cd ios && bundle exec pod install)

# Without the module among the providers codegen generates, the app builds but can't find it at runtime.
if ! grep -rq --include=RCTModuleProviders.mm RNSpotflowGateway ios/build/generated/ios; then
    echo "Codegen did not register RNSpotflowGateway" >&2
    exit 1
fi

# One architecture is enough to compile every source, in half the time.
log="$work/build.log"
status=0
xcodebuild build \
    -workspace "ios/$app.xcworkspace" \
    -scheme "$app" \
    -configuration Debug \
    -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$work/DerivedData" \
    ARCHS=arm64 \
    CODE_SIGNING_ALLOWED=NO \
    > "$log" 2>&1 || status=$?
tail -n 60 "$log"
if [ "$status" -ne 0 ]; then
    echo "::group::Errors"
    grep -E "error:|BUILD FAILED" "$log" | head -n 300 || true
    echo "::endgroup::"
fi
exit "$status"
