#!/bin/bash
set -eu
wasm=$(realpath "${1:?Pass the path to Hello Spark main.wasm}")
: "${VENDORS:?Set VENDORS to the absolute path to Electrobun vendors}"
cd "$(dirname "$0")"
E=$(cd ../../.. && pwd)
: "${ZIG:=$(command -v zig)}"
: "${WORK:=$(mktemp -d)}"
mkdir -p "$WORK"
WORK=$(cd "$WORK" && pwd)
python3 shader.py "$WORK"
xcrun clang++ -mmacosx-version-min=14 -std=c++20 -fobjc-arc -fno-cxx-exceptions -O2 -I"$WORK" -c thunder.mm -o "$WORK/thunder.o"
cp ../../sdks/zig/thunder.zig *.zig rpc.js build.zig.zon "$WORK/"
mkdir -p "$WORK/aot"
cp aot/*.zig "$WORK/aot/"
cd "$WORK"
revision=1b638b7b067ae08f6ec25216f51e065cd29cf55b
if [ ! -d zwasm ]; then
 git init -q zwasm
 git -C zwasm fetch -q --depth=1 https://github.com/zwasm/zwasm.git "$revision"
 git -C zwasm checkout -q --detach FETCH_HEAD
fi
test "$(git -C zwasm rev-parse HEAD)" = "$revision"
if [ "${HOP_JIT:-false}" = true ]; then
 patch="$E/src/hop/native/zwasm-hop-jit.patch"
 git -C zwasm apply --reverse --check "$patch" 2>/dev/null || git -C zwasm apply "$patch"
fi
"$ZIG" build -Dhop-jit="${HOP_JIT:-false}" -Doptimize=ReleaseFast -Delectrobun-sdk="$E/src/sdks/zig/electrobun.zig" -Dui="$E/src/ui-core/src/root.zig"
"$ZIG" build -Doptimize=ReleaseSmall -Delectrobun-sdk="$E/src/sdks/zig/electrobun.zig" -Dui="$E/src/ui-core/src/root.zig" -Dbundle-thunder=false
node "$E/src/browser/hop/build-compiler.mjs" "$WORK/hop-compiler.mjs"
(cd "$E/src/launcher" && "$ZIG" build -Doptimize=ReleaseSmall -p "$WORK/launcher")
app="$WORK/Hello Spark.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources"
# An existing scratch directory may contain the previous host's Dawn library.
rm -f "$app/MacOS/libwebgpu_dawn.dylib"
(cd "$E/src/core" && "$ZIG" build -Doptimize=ReleaseSmall -p "$WORK/core")
if [[ ! -f libNativeWrapper.dylib || -n "$(find "$E/src/native/macos" "$E/src/native/shared" -newer libNativeWrapper.dylib -print -quit)" ]]; then
  "$E/src/hop/native/wrapper.sh" "$WORK/libNativeWrapper.dylib"
fi
cp zig-out/bin/hop "$WORK/core/lib/libElectrobunCore.dylib" libNativeWrapper.dylib "$VENDORS/zig-asar/libasar.dylib" "$app/MacOS/"
cp "$E"/src/sdks/hop/starter/{view.html,style.css,icon.png} "$app/Resources/"
cp "$wasm" "$app/Resources/main.wasm"
cp "$E/src/hop/native/Info.plist" "$app/"
mkdir -p Hop.iconset
for size in 16 32 128 256 512; do
  for scale in 1 2; do
    suffix=""
    if [ "$scale" = 2 ]; then suffix="@2x"; fi
    sips -Z "$((size*scale))" "$app/Resources/icon.png" --out "Hop.iconset/icon_${size}x${size}${suffix}.png" >/dev/null
  done
done
iconutil -c icns Hop.iconset -o "$app/Resources/Hop.icns"
/usr/bin/codesign --force --sign - "$WORK/Hello Spark.app"
/usr/bin/codesign --verify --deep --strict "$WORK/Hello Spark.app"
echo "$app/MacOS/hop"
