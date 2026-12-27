#!/bin/sh
# Standalone Spark host tests shared by the release and quick Linux checks.
set -eu
cd "$(dirname "$0")"
: "${ZIG:=zig}"
export ZIG
node test-rpc.mjs
node test-sockets.mjs
sh test-applications.sh
for module in timers launch lifecycle windows display_commands appearance power clipboard images save_as file_drag sessions storage updates insights sidecars views notifications trays; do
  "$ZIG" test --dep electrobun -Mroot="$module.zig" -Melectrobun=../../sdks/zig/electrobun.zig -lc
done
