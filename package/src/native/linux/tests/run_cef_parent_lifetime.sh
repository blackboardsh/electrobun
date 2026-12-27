#!/usr/bin/env bash
# Pass the Linux release dist directory. Use the staged CEF wrapper and a
# private X server so this test cannot move or minimize a user's windows.
set -euo pipefail
dist="$(realpath "${1:?pass the package/dist directory}")"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
cd "$(dirname "$0")"
mkdir "$work/Resources"
ln -s "$dist/cef" "$work/cef"
"${CXX:-c++}" -std=c++20 -Wall -Wextra -Werror cef_parent_lifetime_test.cpp \
    -pthread ../../shared/pending_resize_queue_test.cpp \
    "$dist/libNativeWrapper_cef.so" -Wl,--allow-shlib-undefined \
    $(pkg-config --cflags --libs gtk+-3.0 x11) -o "$work/check"
cd "$work"
# Exercise the real wrapper through a long installed path with a UTF-8 name.
deep="$PWD"
for ((i=0; i<11; i++)); do deep+="/$(printf '%0100d' "$i")"; done
mkdir -p "$deep"
ln ./check "$deep/Unicode α host"
env LD_LIBRARY_PATH="$dist:$dist/cef" LD_PRELOAD="$dist/cef/libcef.so" \
    "$deep/Unicode α host" --check-executable
timeout 60s dbus-run-session -- xvfb-run -a -s '-screen 0 800x600x24 -noreset' \
    env G_DEBUG=fatal-warnings NO_AT_BRIDGE=1 GSETTINGS_BACKEND=memory XMODIFIERS=@im=none \
    HOME="$work" LD_LIBRARY_PATH="$dist:$dist/cef" LD_PRELOAD="$dist/cef/libcef.so" ./check
