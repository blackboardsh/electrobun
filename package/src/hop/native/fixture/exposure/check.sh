#!/usr/bin/env bash
# Usage: bash check.sh package/dist
set -euo pipefail
kit=$(realpath "${1:?expected the Linux devkit directory}")
src=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
export HOME=$work XDG_DATA_HOME=$work/data XDG_CACHE_HOME=$work/cache XDG_CONFIG_HOME=$work/config XDG_RUNTIME_DIR=$work
mkdir bin Resources
cp "$kit"/{launcher,libNativeWrapper.so,libElectrobunCore.so,libasar.so} bin/
cp "$kit/hop-ui" bin/spark
chmod +x bin/launcher bin/spark
cp "$src"/{style.css,view.html} Resources/
echo '{"mainProcess":"spark","runtime":{"rpcTransport":"native"}}' >Resources/build.json
echo '{"identifier":"test.spark.exposure","version":"1.0.0","name":"Exposure","channel":"dev"}' >Resources/version.json
node "$kit/hop-compiler.mjs" "$src/main.ts" "$work/Resources/main.wasm"
cc -Wall -Wextra -Werror -O2 "$src/expose.c" -lX11 -o observer

# The observer covers a drawing window and sends WM_DELETE_WINDOW. Give it a
# private display with no other apps or window manager, even on a desktop.
unset DISPLAY WAYLAND_DISPLAY XAUTHORITY
dbus-run-session -- xvfb-run -a -s '-screen 0 800x600x24' bash -eu <<'BASH'
export GDK_BACKEND=x11 GDK_SCALE=1 GSETTINGS_BACKEND=memory NO_AT_BRIDGE=1
status=0
for mode in 0 1; do
  echo "HOP_FORCE_CPU=$mode"
  HOP_FORCE_CPU=$mode LD_LIBRARY_PATH=$PWD/bin timeout -k 2 12 ./bin/launcher &
  pid=$!
  timeout 10 ./observer "$DISPLAY" || status=1
  wait "$pid" || status=1
done
exit "$status"
BASH
