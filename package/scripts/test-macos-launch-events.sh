#!/usr/bin/env bash
# Release smoke test against a staged devkit on an interactive macOS desktop.
set -euo pipefail
if [[ "$(uname -s)" != Darwin ]]; then
  echo "SKIP: LaunchServices requires Darwin"
  exit 0
fi
kit="${1:?Pass the directory containing launcher, Core, native wrapper and libasar}"
package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
scratch="$(mktemp -d)"
app="$scratch/Launch Probe é.app"
bin="$app/Contents/MacOS"
resources="$app/Contents/Resources"
events="$scratch/events.log"
identifier="org.electrobun.probe.$(uuidgen)"
cleanup() {
  local register=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  if [[ -x "$register" && -d "$app" ]]; then "$register" -u "$app" >/dev/null || true; fi
  rm -r "$scratch"
}
trap cleanup EXIT
mkdir -p "$bin" "$resources"
cp "$kit"/{launcher,libasar.dylib,libNativeWrapper.dylib,libElectrobunCore.dylib} "$bin/"
xcrun clang++ -std=c++20 -fobjc-arc -framework AppKit -Wl,-rpath,@executable_path \
  "$package_dir/src/native/macos/launch_events.test.mm" -o "$bin/main"
printf '{"mainProcess":"zig"}\n' >"$resources/build.json"
printf '{"identifier":"%s","channel":"dev","name":"Launch Probe"}\n' "$identifier" >"$resources/version.json"
cat >"$app/Contents/Info.plist" <<PLIST
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>launcher</string>
<key>CFBundleIdentifier</key><string>$identifier</string>
<key>CFBundleName</key><string>Launch Probe</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --deep -s - "$app"
touch "$events" "$scratch/File é.txt"
await_line() {
  for _ in {1..120}; do
    if grep -Fq "$1" "$events"; then return; fi
    sleep .1
  done
  cat "$events" >&2
  echo "Timed out waiting for $1" >&2
  exit 1
}
# Explicit targeting exercises LaunchServices without registering any scheme,
# document type or default handler.
open -W -g -a "$app" -u 'electrobun-test-url://cold?state=a%2Bb' &
opened=$!
await_line 'subscribe 0'
await_line '://cold'
open -g -a "$app" -u 'electrobun-test-url://warm'
await_line '://warm'
open -g -a "$app" "$scratch/File é.txt"
await_line 'detach 0'
wait "$opened"
python3 - "$events" <<'PY'
import json, pathlib, sys, unicodedata, urllib.parse
p = pathlib.Path(sys.argv[1])
lines = p.read_text().splitlines()
assert [s for s in lines if not s.startswith("event ")] == ["startup", "subscribe 0", "detach 0"], lines
opens = [json.loads(s[6:]) for s in lines if s.startswith("event ")]
assert len(opens) == 3, opens
assert opens[0] == {"kind":"url","url":"electrobun-test-url://cold?state=a%2Bb"}, opens
assert opens[1] == {"kind":"url","url":"electrobun-test-url://warm"}, opens
url = urllib.parse.urlsplit(opens[2]["url"])
assert opens[2]["kind"] == url.scheme == "file", opens
path = unicodedata.normalize("NFC", urllib.parse.unquote(url.path))
assert pathlib.Path(path).samefile(p.parent / "File é.txt"), opens
print("macOS launch events passed")
PY
