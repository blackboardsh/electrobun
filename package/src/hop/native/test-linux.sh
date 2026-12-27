#!/bin/sh
# Standalone Spark host tests shared by the release and quick Linux checks.
set -eu
cd "$(dirname "$0")"
: "${ZIG:=zig}"
export ZIG
node test-rpc.mjs
node test-sockets.mjs
# Both the compiler checks and simulated sidecar bundles run offline.
DASH_RELEASE_OFFLINE=1 SPARK_AOT_CROSS=0 node --test aot/compile.test.mjs test-sidecars.test.mjs
sh test-applications.sh
sh test-managed-updates-linux.sh
(
  work=$(mktemp -d)
  trap 'rm -f "$work/indexed" "$work/software" "$work/ray-batch"; rmdir "$work"' EXIT
  "${CXX:-c++}" -std=c++17 indexed_test.cpp -o "$work/indexed"
  "$work/indexed"
  "${CXX:-c++}" -std=c++17 software_test.cpp -o "$work/software"
  "$work/software"
  # Cross the 16,384-ray batch boundary with one triangle and require THUNDER_CPU.
  "${CXX:-c++}" -std=c++17 -DTHUNDER_CPU_ONLY -UNDEBUG ray/bvh.cpp ray/test_batch.cpp -o "$work/ray-batch"
  "$work/ray-batch" 1
)
"$ZIG" test guest_string.zig
"$ZIG" test network.zig -lc
# The AOT string tests need no WABT or compiled guest library.
"$ZIG" test aot/component_vm.zig -lc
"$ZIG" test -lc --dep electrobun_ui -Mroot=component_device_test.zig -Melectrobun_ui=../../ui-core/src/root.zig
# Name each input explicitly so the impact planner can follow these tests.
for module in timers.zig launch.zig lifecycle.zig windows.zig display_commands.zig \
  appearance.zig power.zig clipboard.zig images.zig save_as.zig file_drag.zig \
  sessions.zig storage.zig system.zig updates.zig managed_updates_test.zig insights.zig sidecars.zig \
  views.zig notifications.zig trays.zig; do
  "$ZIG" test --dep electrobun -Mroot="$module" -Melectrobun=../../sdks/zig/electrobun.zig -lc
done
