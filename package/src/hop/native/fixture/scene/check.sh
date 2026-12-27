#!/usr/bin/env bash
# Run once from the repository root with a built Linux release devkit.
set -euo pipefail
kit=$(realpath "${1:?expected the Linux devkit directory}")
src=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
if [[ -z "${ZIG:-}" && -x "$src/../../../../../vendors/zig/zig" ]]; then
  export ZIG="$src/../../../../../vendors/zig/zig"
fi
cd "$work"
mkdir Resources
cp "$src/main.ts" .
echo '<gpuview id="scene"></gpuview>' > Resources/view.html
echo 'gpuview { position:absolute; top:0; left:0; width:100%; height:100% }' > Resources/style.css

# Package one constant-color fragment with one output and no bindings.
# The same native shader compiler is already required by build-target.py.
echo '@fragment fn main() -> @location(0) vec4<f32> { return vec4<f32>(0.25,0.65,0.75,1.0); }' > shade.wgsl
naga shade.wgsl shade.spv
{
  printf 'export const shader = "'
  { printf 'TVK1\x01\x00\x00\x00'; cat shade.spv; } | base64 -w 0
  printf '"\n'
} > shader.ts

# Reuse the packaged compiler, both runners and the actual launcher. Compile
# the guest once, then let the releaseFast bundler convert that same Wasm.
node "$kit/hop-compiler.mjs" main.ts Resources/main.wasm
for mode in releaseSmall releaseFast; do
  printf '{"name":"Scene","identifier":"dev.electrobun.scene","version":"1.0.0","optimize":"%s"}\n' "$mode" >app.json
  node "$kit/spark-bundle.mjs" "$kit" "$work/Resources" "$work/$mode" app.json
done
test -s releaseSmall/Scene/Resources/main.wasm
test ! -e releaseSmall/Scene/bin/spark-guest.so
test -s releaseFast/Scene/bin/spark-guest.so
test ! -e releaseFast/Scene/Resources/main.wasm

# Never send synthetic events to an inherited desktop.
unset DISPLAY WAYLAND_DISPLAY XAUTHORITY DBUS_SESSION_BUS_ADDRESS
export HOME=$work XDG_DATA_HOME=$work/data XDG_CACHE_HOME=$work/cache XDG_CONFIG_HOME=$work/config XDG_RUNTIME_DIR=$work
touch "$work/Xauthority"
dbus-run-session -- xvfb-run -a -f "$work/Xauthority" -s '-screen 0 1024x768x24 -nolisten tcp' bash "$src/drive.sh"
