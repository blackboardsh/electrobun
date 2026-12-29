#!/bin/sh
set -eu
cd "$(dirname "$0")"
sdk=$(xcrun --sdk macosx --show-sdk-path)
support="$sdk/System/iOSSupport"
target="$(uname -m)-apple-ios15.0-macabi"
out=$(mktemp -d)
cleanup() {
    for file in "$out/test" "$out/AppDelegate.swift"; do
        if [ -f "$file" ]; then unlink "$file"; fi
    done
    rmdir "$out"
}
trap cleanup EXIT

xcrun clang -fobjc-arc -isysroot "$sdk" -target "$target" -Wall -Wextra -Werror \
    -iframework "$support/System/Library/Frameworks" -isystem "$support/usr/include" \
    -framework Foundation -framework UIKit -framework UserNotifications \
    EBPushNotifications.m notifications_test.m -o "$out/test"
"$out/test"

awk '/^```swift$/ { sample = 1; next } /^```$/ { sample = 0 } sample' README.md > "$out/AppDelegate.swift"
test -s "$out/AppDelegate.swift"
xcrun swiftc -typecheck -swift-version 6 -warnings-as-errors -sdk "$sdk" -target "$target" \
    -Fsystem "$support/System/Library/Frameworks" -I "$support/usr/lib/swift" \
    -Xcc -isystem -Xcc "$support/usr/include" \
    -import-objc-header EBPushNotifications.h "$out/AppDelegate.swift"
echo "Swift example type-checked"
