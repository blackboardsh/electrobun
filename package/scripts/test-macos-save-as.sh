#!/usr/bin/env bash
set -euo pipefail
if [[ "$(uname -s)" != Darwin ]]; then
  echo "SKIP: macOS Save As requires Darwin"
  exit 0
fi
package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_binary="$(mktemp -t electrobun-save-as)"
trap 'rm -f "$test_binary"' EXIT
xcrun clang++ -std=c++20 -fobjc-arc -mmacosx-version-min=14.0 -framework Cocoa \
  "$package_dir/src/native/macos/save_as.test.mm" -o "$test_binary"
"$test_binary"
