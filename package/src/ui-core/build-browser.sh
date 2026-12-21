#!/bin/sh
set -eu
cd "$(dirname "$0")"
out="${SPARK_UI_OUT:-zig-out/browser}"
mkdir -p "$out"
"${ZIG:-../../vendors/zig/zig}" build-exe src/browser.zig -target wasm32-wasi -lc -O ReleaseSmall -fno-entry -mexec-model=reactor -rdynamic --stack 4194304 "-femit-bin=$out/ui.wasm"
cp src/render/ui.wgsl testdata/fonts/Roboto-Subset.ttf testdata/fonts/LICENSE-Roboto.txt "$out/"
