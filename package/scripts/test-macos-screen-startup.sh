#!/usr/bin/env bash
set -euo pipefail
if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "SKIP: macOS screen startup test requires Darwin"
  exit 0
fi
package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/electrobun-screen-startup.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
xcrun --sdk macosx clang++ -std=c++20 -fobjc-arc -fblocks \
  -framework AppKit -framework Carbon -framework CoreGraphics \
  "$package_dir/src/native/macos/screen_startup.test.mm" -o "$test_dir/screen-startup-test"
# A fresh process per iteration catches accidental off-thread lazy initialization.
for iteration in {1..10}; do
  "$test_dir/screen-startup-test"
done
