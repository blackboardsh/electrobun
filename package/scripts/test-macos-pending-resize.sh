#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "SKIP: macOS pending-resize native test requires Darwin"
  exit 0
fi

package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_binary="$(mktemp -t electrobun-pending-resize-test.XXXXXX)"
trap 'rm -f "$test_binary"' EXIT

xcrun clang++ \
  -std=c++20 -O2 -fobjc-arc \
  -framework Foundation \
  "$package_dir/src/native/macos/pending_resize_queue.test.mm" \
  -o "$test_binary"

"$test_binary"
