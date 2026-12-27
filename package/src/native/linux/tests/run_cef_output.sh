#!/usr/bin/env bash
# Execute as an unprivileged user in a networkless test container. Give the
# process its own display, profile and filesystem output directory.
set -euo pipefail
out="$(realpath "${2:?pass the binary output directory}")"
cef="$(realpath "${3:?pass the CEF vendor directory}")"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/bin" "$work/Resources" "$work/profile"
cd "$work/bin"
case "${1:-}" in
  standalone)
    "$out/decoder"
    cp "$out/standalone" ./probe
    ln -s "$cef/Resources/"* "$cef/Release/"*.bin .
    libs="$cef/Release"
    ;;
  *) echo "Expected standalone" >&2; exit 2 ;;
esac
timeout 55s xvfb-run -a -s '-screen 0 800x600x24 -noreset' \
  env -u WAYLAND_DISPLAY -u DBUS_SESSION_BUS_ADDRESS \
  HOME="$work" TMPDIR="$work" XDG_RUNTIME_DIR="$work" XDG_CACHE_HOME="$work/cache" \
  XDG_CONFIG_HOME="$work/config" XDG_DATA_HOME="$work/data" \
  GDK_BACKEND=x11 GDK_SCALE=1 NO_AT_BRIDGE=1 ELECTROBUN_CEF_REMOTE_DEBUGGING_PORT=0 \
  LD_LIBRARY_PATH="$libs" ./probe --ozone-platform=x11 --no-sandbox --disable-gpu \
  --disable-dev-shm-usage --disable-background-networking --password-store=basic
