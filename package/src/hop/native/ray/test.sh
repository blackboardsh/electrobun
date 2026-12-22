#!/bin/bash
# Run on macOS with naga-cli 30.0.2 and Xcode command line tools.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
python3 compile.py query.wgsl --metal "$tmp/query.metal" --spirv "$tmp/query.spv"
python3 compile.py ../../../../../templates/spark-bvh/shadows.wgsl --metal "$tmp/shadows.metal" --spark "$tmp/shaders.ts"
cmp "$tmp/shaders.ts" ../../../../../templates/spark-bvh/shaders.ts
cmp "$tmp/query.metal" ../../../../../templates/rust-bvh/src/query.metal
xcrun clang++ -std=c++20 -mmacosx-version-min=14 -fobjc-arc -framework Metal -framework Foundation test.mm -o "$tmp/test"
cd "$tmp"
MTL_DEBUG_LAYER=1 MTL_CAPTURE_ENABLED=1 ./test "$@"
