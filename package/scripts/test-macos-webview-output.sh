#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "SKIP: macOS webview-output native test requires Darwin"
  exit 0
fi

package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_dir="$(mktemp -d -t electrobun-webview-output)"
test_binary="$test_dir/output-test"
trap 'rm -f "$test_binary"; rmdir "$test_dir"' EXIT

xcrun clang++ \
  -std=c++20 \
  -mmacosx-version-min=14 \
  -fobjc-arc \
  -fblocks \
  -framework Cocoa \
  -framework WebKit \
  "$package_dir/src/native/macos/webview_output.test.mm" \
  -o "$test_binary"

"$test_binary"
