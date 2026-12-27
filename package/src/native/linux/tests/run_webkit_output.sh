#!/usr/bin/env bash
# Private display and in-memory HTML. No print submission or filesystem output.
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${CXX:-c++}" -std=c++17 -Wall -Werror -Wextra -Ifake-download webkit_download_session_test.cpp \
    -o "$work/download" $(pkg-config --cflags --libs gobject-2.0)
G_DEBUG=fatal-warnings "$work/download"
"${CXX:-c++}" -std=c++17 -Wall -Werror -Wextra -pthread webkit_output_test.cpp \
    -o "$work/check" $(pkg-config --cflags --libs webkit2gtk-4.1)
HOME="$work" XDG_RUNTIME_DIR="$work" GDK_BACKEND=x11 GDK_SCALE=1 NO_AT_BRIDGE=1 \
  WEBKIT_DISABLE_DMABUF_RENDERER=1 xvfb-run -a "$work/check"
