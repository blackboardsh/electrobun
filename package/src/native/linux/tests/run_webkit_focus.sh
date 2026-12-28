#!/usr/bin/env bash
# Use a private X display. No page URL, JavaScript bridge or desktop session.
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${CXX:-c++}" -std=c++17 -Wall -Werror -Wextra webkit_focus_test.cpp \
  -o "$work/focus" $(pkg-config --cflags --libs webkit2gtk-4.1 x11) -ldl
HOME="$work" XDG_RUNTIME_DIR="$work" GDK_BACKEND=x11 NO_AT_BRIDGE=1 \
  WEBKIT_DISABLE_DMABUF_RENDERER=1 xvfb-run -a "$work/focus"
