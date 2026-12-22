#!/bin/bash
# Development fixture only. Use a devkit directory with libNativeWrapper.dylib.
set -euo pipefail
cd "$(dirname "$0")"
kit="${1:?Pass the macOS devkit bin directory}"
arch=$(uname -m)
[[ "$arch" != arm64 ]] || arch=aarch64
work="${RAY_BUILD_DIR:-$PWD/../build/ray}"
python3 compile.py ../../../../../templates/spark-bvh/shadows.wgsl --spark ../../../../../templates/spark-bvh/shaders.ts
python3 ../build-target.py --out "$work" --devkit "$kit"
fixture="$work/$arch-macos/fixture"
cp ../../../../../templates/spark-bvh/{view.html,style.css} "$fixture/Resources/"
if [[ "${2:-}" = --test ]]; then
    node smoke.mjs "$fixture/Resources/main.wasm" "${3:-}"
    exec "$fixture/bin/hop" --kitchen-test
fi
node ../../../browser/hop/build-compiler.mjs "$work/compiler.mjs"
node "$work/compiler.mjs" ../../../../../templates/spark-bvh/main.ts "$fixture/Resources/main.wasm"
exec "$fixture/bin/hop"
