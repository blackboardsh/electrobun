#!/bin/sh
# The Linux popup test uses the native menu parser without opening a display.
set -eu
cd "$(dirname "$0")"
check=$(mktemp "${TMPDIR:-/tmp}/spark-update-menu.XXXXXXXX")
trap 'unlink "$check"' EXIT
"${CXX:-c++}" -std=c++17 -fno-exceptions -fno-rtti -I../../native/shared \
  managed_updates_linux_test.cpp -o "$check"
"$check"
