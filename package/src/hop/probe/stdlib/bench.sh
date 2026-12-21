#!/bin/sh
set -eu
src=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
"${ZIG:-zig}" build-exe -target wasm32-freestanding -O ReleaseFast -fno-entry -rdynamic "$src/lib.zig" -femit-bin=zig.wasm
"${RUSTC:-rustc}" "$src/lib.rs" --crate-type=cdylib --target=wasm32-unknown-unknown -C opt-level=3 -C panic=abort -C strip=symbols -o rust.wasm
node "$src/build.mjs"
for engine in "${@:-node}"; do
    echo "$engine"
    "$engine" "$src/run.mjs"
done
