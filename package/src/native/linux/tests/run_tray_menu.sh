#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror -Wno-deprecated-declarations tray_menu_test.cpp \
    -o "$work/check" $(pkg-config --cflags --libs ayatana-appindicator3-0.1 gtk+-3.0)
cd "$work"
export HOME="$work" XDG_RUNTIME_DIR="$work" GSETTINGS_BACKEND=memory NO_AT_BRIDGE=1
export GDK_BACKEND=x11 G_DEBUG=fatal-criticals GIO_USE_VFS=local
unset WAYLAND_DISPLAY
dbus-run-session -- xvfb-run -a bash -ec '
    export DBUS_SYSTEM_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS"
    ./check
'
