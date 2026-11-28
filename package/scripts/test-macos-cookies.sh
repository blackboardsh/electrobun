#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "SKIP: macOS cookie integration test requires Darwin"
  exit 0
fi

package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/electrobun-cookies.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT

xcrun --sdk macosx clang++ -std=c++20 -fobjc-arc -fblocks \
  -framework AppKit -framework WebKit \
  "$package_dir/src/native/macos/cookie_properties.test.mm" \
  -o "$test_dir/cookie-properties-test"
"$test_dir/cookie-properties-test"
