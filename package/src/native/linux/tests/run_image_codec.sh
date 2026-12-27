#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
flags=(-std=c++17 -Wall -Werror -Wextra -pthread)
if pkg-config --exists ayatana-appindicator3-0.1; then
    "${CXX:-c++}" "${flags[@]}" -DTEST_TRAY image_codec_test.cpp -o "$work/images" \
        $(pkg-config --cflags --libs ayatana-appindicator3-0.1 gtk+-3.0)
    HOME="$work" XDG_RUNTIME_DIR="$work" TMPDIR="$work" GDK_BACKEND=x11 NO_AT_BRIDGE=1 GIO_USE_VFS=local \
        dbus-run-session -- xvfb-run -a env EB_PRIVATE_TRAY_TEST=1 "$work/images"
else
    "${CXX:-c++}" "${flags[@]}" image_codec_test.cpp -o "$work/images" \
        $(pkg-config --cflags --libs gdk-pixbuf-2.0)
    "$work/images"
fi
