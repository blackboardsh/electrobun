#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror -pthread power_test.cpp \
    -o "$work/check" $(pkg-config --cflags --libs gio-2.0)
cd "$work"
export G_DEBUG=fatal-warnings HOME="$work" XDG_RUNTIME_DIR="$work"
# Never touch either host bus. Run under a fresh session without activation.
mkdir -p empty
export XDG_DATA_DIRS="$work/empty"
dbus-run-session -- bash -ec '
    export DBUS_SYSTEM_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS"
    ./check unsupported
    ./check serve &
    pid=$!
    trap "kill $pid; wait $pid || true" EXIT
    gdbus wait --session --timeout 5 org.electrobun.MockPower
    ./check observe
'
