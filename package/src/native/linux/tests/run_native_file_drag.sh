#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${CXX:-c++}" -std=c++17 -Wall -Werror -Wextra native_file_drag_test.cpp \
  -o "$work/drag" $(pkg-config --cflags --libs gtk+-3.0 x11 xtst)
"${CXX:-c++}" -std=c++17 -Wall -Werror -Wextra webkit_file_drag_test.cpp \
  -o "$work/webdrag" $(pkg-config --cflags --libs webkit2gtk-4.1 x11 xtst)
export HOME="$work" XDG_RUNTIME_DIR="$work" GDK_SCALE=2 GDK_BACKEND=x11 NO_AT_BRIDGE=1
unset GDK_CORE_DEVICE_EVENTS
GDK_SCALE=1 WEBKIT_DISABLE_DMABUF_RENDERER=1 xvfb-run -a "$work/webdrag"
xvfb-run -a "$work/drag"
GDK_CORE_DEVICE_EVENTS=1 xvfb-run -a "$work/drag"
