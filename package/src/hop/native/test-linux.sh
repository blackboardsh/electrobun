#!/bin/sh
# Standalone Spark host tests shared by the release and quick Linux checks.
set -eu
cd "$(dirname "$0")"
: "${ZIG:=zig}"
export ZIG
node test-rpc.mjs
node test-sockets.mjs
sh test-applications.sh
(
  work=$(mktemp -d)
  trap 'rm -f "$work/indexed" "$work/software"; rmdir "$work"' EXIT
  "${CXX:-c++}" -std=c++17 indexed_test.cpp -o "$work/indexed"
  "$work/indexed"
  "${CXX:-c++}" -std=c++17 software_test.cpp -o "$work/software"
  "$work/software"
)
"$ZIG" test guest_string.zig
"$ZIG" test -lc --dep electrobun_ui -Mroot=component_device_test.zig -Melectrobun_ui=../../ui-core/src/root.zig
# Name each input explicitly so the impact planner can follow these tests.
for module in timers.zig launch.zig lifecycle.zig windows.zig display_commands.zig \
  appearance.zig power.zig clipboard.zig images.zig save_as.zig file_drag.zig \
  sessions.zig storage.zig system.zig updates.zig insights.zig sidecars.zig \
  views.zig notifications.zig trays.zig; do
  "$ZIG" test --dep electrobun -Mroot="$module" -Melectrobun=../../sdks/zig/electrobun.zig -lc
done
