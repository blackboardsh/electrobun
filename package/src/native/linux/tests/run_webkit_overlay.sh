#!/usr/bin/env bash
# Run in a private 800x600 Xvfb server. XTest moves the virtual pointer.
set -eu
cd "$(dirname "$0")"
export NO_AT_BRIDGE=1
export OUTER_DISPLAY="$DISPLAY"
export XDG_RUNTIME_DIR
XDG_RUNTIME_DIR=$(mktemp -d)
cleanup() {
  for pid in $(jobs -p); do kill "$pid" || true; done
  wait || true
  rm -rf "$XDG_RUNTIME_DIR"
}
trap cleanup EXIT
probe="$XDG_RUNTIME_DIR/overlay"
log="$XDG_RUNTIME_DIR/weston.log"
"${CXX:-c++}" -std=c++17 -Wall -Werror -Wextra webkit_overlay_test.cpp \
  -o "$probe" $(pkg-config --cflags --libs webkit2gtk-4.1 xtst x11)

xcompmgr -n &
comp=$!
sleep .4
GDK_BACKEND=x11 "$probe"
NATIVE_HOST=1 GDK_BACKEND=x11 "$probe"
kill "$comp"
wait "$comp" || true

# Drive both Wayland and XWayland clients through the same outer X11
# display. Observe the composited desktop independently of GTK's hit tests.
export WAYLAND_DISPLAY=wayland-test
weston --no-config --socket="$WAYLAND_DISPLAY" --shell=kiosk-shell.so \
  --backend=x11-backend.so --width=800 --height=600 --xwayland \
  --renderer=pixman --idle-time=0 >"$log" 2>&1 &
for _ in {1..100}; do
  grep -q 'xserver listening on display' "$log" && break
  sleep .1
done
xd=$(sed -n 's/.*xserver listening on display \(:[0-9]*\).*/\1/p' "$log" | tail -1)
if [[ -z "$xd" ]]; then cat "$log"; exit 1; fi
GDK_BACKEND=wayland "$probe"
DISPLAY="$xd" GDK_BACKEND=x11 "$probe"
