#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
"${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror -pthread ui_frame_test.cpp \
    -o "$work/check" $(pkg-config --cflags --libs glib-2.0)
G_DEBUG=fatal-warnings timeout 5 "$work/check"
