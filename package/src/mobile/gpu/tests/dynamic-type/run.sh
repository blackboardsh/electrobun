#!/bin/bash
# Apple Silicon, Zig 0.17, naga-cli 30, Xcode 16 and iOS 18 or later.
# Run ./run.sh com.apple.CoreSimulator.SimRuntime.iOS-18-3
set -euo pipefail
runtime=${1:?Pass an installed iOS Simulator runtime identifier}
cd "$(dirname "$0")/../.."
tests=tests/dynamic-type
out=$(mktemp -d)
device=
cleanup() {
    if [[ -n "$device" ]]; then
        xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
        xcrun simctl delete "$device"
    fi
    rm -rf "$out"
}
trap cleanup EXIT
app="$out/SizeCheck.app"
bundle=dev.electrobun.sizecheck
mkdir "$app"
python3 ../../hop/native/shader.py "$out" ../../ui-core/src/render/ui.wgsl
"${ZIG:-zig}" build-lib -target aarch64-ios.17.0-simulator -OReleaseSmall -static -fPIC -lc \
    --dep electrobun_ui --dep mobile_app --dep component_device -Mroot=engine.zig \
    --dep electrobun_ui -Mmobile_app="$tests/fixture.zig" \
    --dep electrobun_ui -Mcomponent_device=../../hop/native/component_device.zig \
    -Melectrobun_ui=../../ui-core/src/root.zig -femit-bin="$out/engine.a"
xcrun --sdk iphonesimulator clang++ -std=c++20 -fobjc-arc -target arm64-apple-ios17.0-simulator \
    -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" -I. -I"$out" \
    -framework UIKit -framework Foundation -framework QuartzCore -framework CoreGraphics \
    -framework CoreText -framework ImageIO -framework Metal "$tests/probe.mm" EBGPUViewController.mm \
    metal.mm "$out/engine.a" -o "$app/SizeCheck"
cat > "$app/Info.plist" <<PLIST
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle</string>
<key>CFBundleExecutable</key><string>SizeCheck</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleName</key><string>SizeCheck</string>
<key>MinimumOSVersion</key><string>17.0</string>
<key>CFBundleSupportedPlatforms</key><array><string>iPhoneSimulator</string></array>
<key>UILaunchScreen</key><dict/>
<key>UIApplicationSceneManifest</key><dict>
<key>UISceneConfigurations</key><dict>
<key>UIWindowSceneSessionRoleApplication</key><array><dict>
<key>UISceneDelegateClassName</key><string>Probe</string>
</dict></array></dict></dict>
</dict></plist>
PLIST
device=$(xcrun simctl create SizeCheck com.apple.CoreSimulator.SimDeviceType.iPhone-16 "$runtime")
echo "Temporary simulator $device"
xcrun simctl bootstatus "$device" -b >"$out/boot.log"
xcrun simctl install "$device" "$app"
result="$(xcrun simctl get_app_container "$device" "$bundle" data)/Documents/result"
largest=accessibility-extra-extra-extra-large
xcrun simctl ui "$device" content_size "$largest"
xcrun simctl launch "$device" "$bundle"
check() {
    if [[ "$2" == live ]]; then xcrun simctl ui "$device" content_size "$1"; fi
    for ((i=0; i<150; ++i)); do
        if [[ -f "$result" ]] && grep "^OK $1 " "$result"; then return; fi
        sleep 0.1
    done
    echo "No matching layout for $1" >&2
    cat "$result" >&2
    exit 1
}
check "$largest" cold
check large live
check extra-small live
check "$largest" live
check large live
