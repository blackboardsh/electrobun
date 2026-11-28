#!/usr/bin/env bash
set -euo pipefail
if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "SKIP: macOS global-shortcut test requires Darwin"
  exit 0
fi
package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/electrobun-shortcuts.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun --sdk macosx clang++ -std=c++20 -fobjc-arc -fblocks \
  -framework AppKit -framework Carbon -framework ApplicationServices \
  "$package_dir/src/native/macos/global_shortcuts.test.mm" -o "$test_dir/shortcuts-test"
app_dir="$test_dir/Shortcut Regression.app"
mkdir -p "$app_dir/Contents/MacOS"
cp "$test_dir/shortcuts-test" "$app_dir/Contents/MacOS/shortcuts-test"
test_bundle_id="sh.blackboard.electrobun.tests.shortcuts.$(uuidgen)"
cat > "$app_dir/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$test_bundle_id</string>
<key>CFBundleExecutable</key><string>shortcuts-test</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleName</key><string>Shortcut Regression</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$app_dir" >/dev/null 2>&1
result_path="$test_dir/result"
open -W -n --stdout "$test_dir/stdout" --stderr "$test_dir/stderr" "$app_dir" --args --result "$result_path"
cat "$test_dir/stdout" "$test_dir/stderr"
[[ "$(cat "$result_path" 2>/dev/null)" == "PASS" ]]
