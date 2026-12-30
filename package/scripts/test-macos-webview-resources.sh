#!/bin/bash
# Requires the macOS CEF vendors and process_helper from a native build.
set -euo pipefail
cd "$(dirname "$0")/.."
V="${ELECTROBUN_VENDORS:-$PWD/vendors}"
P="$PWD/src/native/macos"
# Match build.ts, which names the Intel vendor directory macos-x64.
arch="$(uname -m)"
if [[ "$arch" == x86_64 ]]; then arch=x64; fi
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
C="$tmp/Fixture.app/Contents"
H="$C/Frameworks/Fixture Helper.app/Contents"
D="$C/Resources/app/views/fixture"
mkdir -p "$C/MacOS" "$H/MacOS" "$D/__electrobun_resource"
cp "${ELECTROBUN_PROCESS_HELPER:-src/native/build/process_helper}" "$H/MacOS/Fixture Helper"
framework="$V/cef/Release/Chromium Embedded Framework.framework"
if [[ -n "${ELECTROBUN_CEF_SANDBOX_TEST:-}" ]]; then
  # The system sandbox denies links outside the application bundle.
  cp -cR "$framework" "$C/Frameworks/" || cp -R "$framework" "$C/Frameworks/"
  echo probe > "$tmp/private.txt"
  test -r "$tmp/private.txt"
  xcrun clang++ -std=c++20 -ObjC++ -fobjc-arc -I"$V/cef" \
    -DELECTROBUN_TEST_SANDBOX_FILE=\""$tmp/private.txt"\" \
    "$P/cef_process_helper_mac.cc" -o "$H/MacOS/Fixture Helper" \
    -framework Cocoa -L"$V/cef/build/libcef_dll_wrapper" -lcef_dll_wrapper
else
  ln -s "$framework" "$C/Frameworks/"
fi
ln -s "$V/zig-asar/libasar.dylib" "$C/MacOS/"
for bundle in "$C" "$H"; do
  name=Fixture
  if [[ "$bundle" == "$H" ]]; then name="Fixture Helper"; fi
  policy=LSBackgroundOnly
  if [[ "${ELECTROBUN_CEF_OUTPUT_TEST:-}" == 1 && "$bundle" == "$C" ]]; then
    policy=LSUIElement
  fi
  cat >"$bundle/Info.plist" <<PLIST
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$name</string>
<key>CFBundleIdentifier</key><string>dev.electrobun.resources.${name// /}</string>
<key>CFBundleName</key><string>$name</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>$policy</key><true/>
</dict></plist>
PLIST
done

# ELECTROBUN_CEF_OUTPUT_TEST=1 or both requires a disposable logged-in GUI session.
# The viewport probe writes its screen and print fixture into this bundle.

# After initWebview, switch only the fixture process to another package.
# Its deferred custom preload and renderer must both use the original tree.
mkdir -p "$C/alternate/MacOS" "$C/alternate/Resources/app/views/fixture"
for tree in original alternate; do
  dir="$D"
  if [[ "$tree" == alternate ]]; then dir="$C/alternate/Resources/app/views/fixture"; fi
  echo "window.preloadTree = '$tree';" >"$dir/marker.js"
  cat >"$dir/marker.html" <<HTML
<!doctype html><html><head></head><body><script>
window.__electrobunEventBridge.postMessage('$tree/' + window.preloadTree);
</script></body></html>
HTML
done

# Both files must be unreachable even when the host rejects a request.
: >"$D/empty.bin"
echo FALLBACK >"$D/__electrobun_resource/file"
echo FALLBACK >"$D/__electrobun_resource/iframe"
cat >"$D/index.html" <<'HTML'
<!doctype html><body><script>
const send = text => window.__electrobunEventBridge.postMessage(text);
window.addEventListener('load', async () => {
  // Defer until the browser has observed the renderer's first commit.
  await new Promise(resolve => setTimeout(resolve, 100));
  const reload = sessionStorage.getItem('reload');
  try {
    const response = await fetch('/__electrobun_resource/file', { headers: { Range: 'bytes=2-5' } });
    if (reload || response.status !== 206 || response.headers.get('Content-Range') !== 'bytes 2-5/8'
        || response.headers.has('Access-Control-Allow-Origin')
        || response.headers.get('Cache-Control') !== 'no-store' || await response.text() !== 'CDEF') {
      return send('unexpected-response');
    }
    send('range-ok');
    sessionStorage.setItem('reload', '1');
    location.reload();
  } catch {
    send(reload ? 'reload-denied' : 'range-denied');
  }
});
if (!sessionStorage.getItem('reload')) document.write('<iframe src="/child.html"></iframe>');
</script>
HTML
cat >"$D/child.html" <<'HTML'
<!doctype html><body><script>
fetch('/__electrobun_resource/iframe').then(
  () => window.__electrobunEventBridge.postMessage('unexpected-iframe-response'),
  () => window.__electrobunEventBridge.postMessage('iframe-denied')
);
</script>
HTML
# Opt-in CPU/latency probe. Keep asserts enabled in the optimized fixture.
# The flat fixture deliberately exercises the missing-ASAR-entry fallback.
flags=(-std=c++20)
if [[ "${ELECTROBUN_CEF_ASSET_BENCH:-}" == 1 ]]; then
  flags+=(-Os)
  archive="$tmp/archive/views/fixture"
  mkdir -p "$archive"
  for size in 4096 1048576; do
    head -c "$size" /dev/zero | LC_ALL=C tr '\000' F >"$D/flat-$size.bin"
    head -c "$size" /dev/zero | LC_ALL=C tr '\000' A >"$archive/asar-$size.bin"
  done
  "$V/zig-asar/zig-asar" pack "$tmp/archive" "$C/Resources/app.asar"
fi
xcrun clang++ "${flags[@]}" -mmacosx-version-min=14.0 -fobjc-arc -fno-objc-msgsend-selector-stubs \
  -I"$V/cef" -I"$V/wgpu/macos-$arch/include" "$P/webview_resources_cef.test.mm" \
  "$P/../shared/webview_html.cpp" "$P/../shared/wgpu_cube.cpp" "$P/../shared/wgpu_request.cpp" \
  "$P/../shared/wgpu_readback.cpp" "$P/../shared/wgpu_status.cpp" \
  "$V/zig-asar/libasar.dylib" -framework Cocoa -framework WebKit -framework QuartzCore \
  -framework Metal -framework MetalKit -framework UserNotifications -framework Carbon -framework IOKit \
  -F"$V/cef/Release" -framework 'Chromium Embedded Framework' \
  -L"$V/cef/build/libcef_dll_wrapper" -lcef_dll_wrapper -Wl,-rpath,@executable_path \
  -o "$C/MacOS/Fixture"
run_fixture() (
  cd "$1/MacOS"
  export ELECTROBUN_CEF_OUTPUT_TEST="$2"
  local log="$tmp/fixture-${3:-default}.log"
  # macOS denies nested sandbox initialization. Use Chromium's own
  # sandbox for this run, retaining the offline proxy and resolver rules.
  local runner=(/usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network-outbound)' ./Fixture)
  if [[ -n "${ELECTROBUN_CEF_SANDBOX_TEST:-}" ]]; then runner=(./Fixture); fi
  "${runner[@]}" \
    --disable-background-networking --disable-component-update --disable-domain-reliability \
    --disable-sync --disable-default-apps '--host-resolver-rules=MAP * ~NOTFOUND' \
    --proxy-server=127.0.0.1:9 --disable-gpu --no-first-run --disable-breakpad \
    --disable-crash-reporter --use-mock-keychain 2>&1 | tee "$log"
  if [[ -n "${ELECTROBUN_CEF_SANDBOX_TEST:-}" ]]; then
    grep -q 'PASS CEF renderer denied fixture file' "$log"
  fi
)
if [[ "${ELECTROBUN_CEF_WORKER_TEST:-}" == 1 ]]; then
  # Same executable and bundle, different startup profiles. Both launches
  # must finish the renderer checks, then reuse the first profile on restart.
  ELECTROBUN_CEF_WORKER=worker-one run_fixture "$C" 0 one &
  first=$!
  ELECTROBUN_CEF_WORKER=worker-two run_fixture "$C" 0 two &
  second=$!
  status=0
  wait "$first" || status=1
  wait "$second" || status=1
  [[ "$status" == 0 ]]
  roots=("$C"/fixture/dev/cef-workers/*/CEF)
  [[ "${#roots[@]}" == 2 && -d "${roots[0]}" && -d "${roots[1]}" ]]
  ELECTROBUN_CEF_WORKER=worker-one run_fixture "$C" 0 restarted
  for phase in one two restarted; do
    grep -q 'Resource probe reload-denied' "$tmp/fixture-$phase.log"
  done
  echo 'PASS parallel CEF workers and restart'
elif [[ "${ELECTROBUN_CEF_OUTPUT_TEST:-}" == both ]]; then
  # Reuse the compiled test while keeping the two profiles, activation
  # policies and renderer processes independent. Preserve framework links.
  mkdir "$tmp/viewport"
  cp -RP "$tmp/Fixture.app" "$tmp/viewport/"
  gui="$tmp/viewport/Fixture.app/Contents"
  sed 's/LSBackgroundOnly/LSUIElement/' "$C/Info.plist" > "$gui/Info.plist"
  run_fixture "$C" 0
  run_fixture "$gui" 1
else
  run_fixture "$C" "${ELECTROBUN_CEF_OUTPUT_TEST:-0}"
fi
