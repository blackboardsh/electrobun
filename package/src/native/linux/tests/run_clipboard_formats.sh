#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${CXX:-c++}" -std=c++17 -Wall -Werror -Wextra clipboard_formats_test.cpp \
    -o "$work/check" $(pkg-config --cflags --libs gtk+-3.0)
cd "$work"
HOME="$work" XDG_RUNTIME_DIR="$work" GDK_BACKEND=x11 NO_AT_BRIDGE=1 \
  xvfb-run -a bash -ec '
    export EB_PRIVATE_CLIPBOARD_TEST=1
    ./check serve &
    pid=$!
    trap "kill $pid; wait $pid || true" EXIT
    for i in {1..100}; do
        if [[ -f ready ]]; then break; fi
        sleep 0.05
    done
    test -f ready
    ./check
'
