#!/usr/bin/env bash
set -euo pipefail
if [[ "$(uname -s)" != Darwin ]]; then
  echo "SKIP: macOS system appearance requires Darwin"
  exit 0
fi
package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_binary="$(mktemp -t electrobun-system-appearance)"
trap 'rm -f "$test_binary"' EXIT
xcrun clang++ -std=c++20 -fobjc-arc -mmacosx-version-min=14.0 -framework AppKit \
  "$package_dir/src/native/macos/system_appearance.test.mm" -o "$test_binary"
"$test_binary"
