#!/usr/bin/env bash
set -eu
here=$(cd "$(dirname "$0")" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
"${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror -pthread \
  "$here/x11_event_source_test.cpp" -o "$scratch/test" $(pkg-config --cflags --libs glib-2.0 x11)
HOME="$scratch" G_DEBUG=fatal-warnings timeout 15s xvfb-run -a -s "-screen 0 800x600x24 -noreset" "$scratch/test"
