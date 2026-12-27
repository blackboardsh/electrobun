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
  trap 'rm -f "$work/indexed"; rmdir "$work"' EXIT
  "${CXX:-c++}" -std=c++17 indexed_test.cpp -o "$work/indexed"
  "$work/indexed"
)
"$ZIG" test guest_string.zig
"$ZIG" test -lc --dep electrobun_ui -Mroot=component_device_test.zig -Melectrobun_ui=../../ui-core/src/root.zig
for module in timers launch lifecycle windows display_commands appearance power clipboard images save_as file_drag sessions storage updates insights sidecars views notifications trays; do
  "$ZIG" test --dep electrobun -Mroot="$module.zig" -Melectrobun=../../sdks/zig/electrobun.zig -lc
done
