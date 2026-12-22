#!/bin/bash
# Development fixture only. Use a devkit directory with libNativeWrapper.dylib.
set -euo pipefail
cd "$(dirname "$0")"
kit="${1:?Pass the macOS devkit bin directory}"
arch=$(uname -m)
[[ "$arch" != arm64 ]] || arch=aarch64
work="${RAY_BUILD_DIR:-$PWD/../build/ray}"
python3 compile.py example/shadows.wgsl --spark example/shader.ts
python3 ../build-target.py --out "$work" --devkit "$kit"
fixture="$work/$arch-macos/fixture"
cp example/{view.html,style.css} "$fixture/Resources/"
if [[ "${2:-}" = --test ]]; then
    node smoke.mjs "$fixture/Resources/main.wasm" "${3:-}"
    exec "$fixture/bin/hop" --kitchen-test
fi
node ../../../browser/hop/build-compiler.mjs "$work/compiler.mjs"
node "$work/compiler.mjs" example/main.ts "$fixture/Resources/main.wasm"
exec "$fixture/bin/hop"
