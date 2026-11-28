#!/usr/bin/env bash
set -euo pipefail
if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "SKIP: macOS shortcut OS-delivery test requires Darwin"
  exit 0
fi
# This interactive regression requires the existing test host to be allowed to
# post input. The freshly signed application under test must have no
# Accessibility permission. No permissions are requested or changed here.
package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/electrobun-shortcut-delivery.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun --sdk macosx clang++ -std=c++20 -fobjc-arc -fblocks \
  -framework AppKit -framework Carbon -framework ApplicationServices \
  "$package_dir/src/native/macos/global_shortcut_delivery.test.mm" -o "$test_dir/injector"
permission_status=0
"$test_dir/injector" --can-post || permission_status=$?
if [[ "$permission_status" == 77 ]]; then exit 0; fi
if [[ "$permission_status" != 0 ]]; then exit "$permission_status"; fi
app_dir="$test_dir/Shortcut Delivery.app"
mkdir -p "$app_dir/Contents/MacOS"
cp "$test_dir/injector" "$app_dir/Contents/MacOS/probe"
test_bundle_id="sh.blackboard.electrobun.tests.shortcutdelivery.$(uuidgen)"
cat > "$app_dir/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$test_bundle_id</string>
<key>CFBundleExecutable</key><string>probe</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleName</key><string>Shortcut Delivery</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$app_dir" >/dev/null 2>&1
result_path="$test_dir/result"
open -W -n --stdout "$test_dir/stdout" --stderr "$test_dir/stderr" "$app_dir" --args --result "$result_path" &
launch_pid=$!
for attempt in {1..200}; do
  if [[ -f "$result_path.ready" || -f "$result_path" ]]; then break; fi
  sleep 0.1
done
inject_status=1
if [[ -f "$result_path.ready" ]]; then
  inject_status=0
  "$test_dir/injector" --inject || inject_status=$?
fi
launch_status=0
wait "$launch_pid" || launch_status=$?
cat "$test_dir/stdout" "$test_dir/stderr"
[[ "$inject_status" == 0 && "$launch_status" == 0 ]]
[[ "$(cat "$result_path" 2>/dev/null)" == 'PASS: AX-untrusted background app received OS global hot-key delivery' ]]
