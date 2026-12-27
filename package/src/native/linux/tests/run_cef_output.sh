#!/usr/bin/env bash
# Execute as an unprivileged user in a networkless test container. Give the
# process its own display, profile and filesystem output directory.
set -euo pipefail
out="$(realpath "${2:?pass the binary output directory}")"
root="$(realpath "${3:?pass the CEF vendor or staged dist directory}")"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/bin" "$work/Resources" "$work/profile"
cd "$work/bin"
extra=()
paths=()
case "${1:-}" in
  resources|standalone)
    cef="$root"
    if [[ "$1" == standalone ]]; then "$out/decoder"; fi
    cp "$out/$1" ./probe
    # Chromium locates ICU data relative to the loaded library. Keep the
    # loader, resource and locale paths together in this private runtime.
    ln -s "$cef/Release/libcef.so" "$cef/Resources/"* "$cef/Release/"*.bin .
    libs="$work/bin"
    paths=("--resources-dir-path=$work/bin" "--locales-dir-path=$work/bin/locales")
    ;;
  wrapper)
    mkdir -p ../Resources/app/views/fixture
    echo '{"chromiumFlags":{"disable-gpu":true,"disable-background-networking":true,"disable-dev-shm-usage":true,"force-device-scale-factor":"1"}}' > ../Resources/build.json
    cp "$out/wrapper" ./probe
    cp "$root/process_helper" "./probe Helper"
    ln -s "$root/cef" ./cef
    ln -s "$root/cef/"{*.pak,*.dat,*.bin,locales} .
    libs="$root:$root/cef"
    extra=("LD_PRELOAD=$root/cef/libcef.so")
    ;;
  *) echo "Expected resources, standalone or wrapper" >&2; exit 2 ;;
esac
test -r ./icudtl.dat && test -d ./locales || { echo "Missing CEF ICU data or locales" >&2; exit 1; }
timeout --kill-after=5s 55s xvfb-run -a -s '-screen 0 800x600x24 -noreset' \
  env -u WAYLAND_DISPLAY -u DBUS_SESSION_BUS_ADDRESS \
  HOME="$work" TMPDIR="$work" XDG_RUNTIME_DIR="$work" XDG_CACHE_HOME="$work/cache" \
  XDG_CONFIG_HOME="$work/config" XDG_DATA_HOME="$work/data" \
  GDK_BACKEND=x11 GDK_SCALE=1 NO_AT_BRIDGE=1 ELECTROBUN_CEF_REMOTE_DEBUGGING_PORT=0 \
  LD_LIBRARY_PATH="$libs" "${extra[@]}" ./probe --ozone-platform=x11 --no-sandbox --disable-gpu \
  --disable-dev-shm-usage --disable-background-networking --password-store=basic "${paths[@]}"
