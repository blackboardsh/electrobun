#!/bin/sh
# Build outside the source tree. No changes to Hutch or installed devkits.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
: "${ZIG:=$(command -v zig)}"
work=$(mktemp -d "${TMPDIR:-/tmp}/hop-probe.XXXXXX")
echo "Probe files at $work"
cd "$work"
checkout() {
  git init -q "$1"
  git -C "$1" fetch -q --depth=1 "https://github.com/$2.git" "$3"
  git -C "$1" checkout -q --detach FETCH_HEAD
  test "$(git -C "$1" rev-parse HEAD)" = "$3"
}
checkout zwasm zwasm/zwasm 1b638b7b067ae08f6ec25216f51e065cd29cf55b
checkout wamr bytecodealliance/wasm-micro-runtime e14f74585e841401c626c217217e88eb8ab27094
git -C zwasm apply "$here/windows-arm64.patch"
cp "$here"/*.zig "$here"/build.zig.zon .
node "$here/fixture.mjs"
"$ZIG" build -Doptimize=ReleaseSmall
"$ZIG" build -Doptimize=ReleaseSmall -Dpure=true
cmake -S wamr -B wbuild -G Ninja -DCMAKE_BUILD_TYPE=MinSizeRel \
  -DWAMR_BUILD_AOT=0 -DWAMR_BUILD_LIBC_BUILTIN=0 -DWAMR_BUILD_LIBC_WASI=0 \
  -DWAMR_BUILD_SIMD=0 -DWAMR_BUILD_FAST_INTERP=1 -DWAMR_BUILD_INSTRUCTION_METERING=1
cmake --build wbuild -j4
"$ZIG" build-exe "$here/wamr.zig" -Iwamr/core/iwasm/include "$here/wamr.c" wbuild/libiwasm.a -lc -O ReleaseSmall -fstrip -femit-bin=hop-wamr
node "$here/bench.mjs"
if [ "${MATRIX:-0}" = 1 ]; then
  for target in aarch64-macos x86_64-macos aarch64-linux-musl x86_64-linux-musl aarch64-windows-gnu x86_64-windows-gnu; do
    "$ZIG" build -Dtarget="$target" -Doptimize=ReleaseSmall -p "$work/$target"
    file "$target"/bin/*
  done
fi
