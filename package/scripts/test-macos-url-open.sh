#!/usr/bin/env bash
set -euo pipefail
if [[ "$(uname -s)" != Darwin ]]; then
  echo "SKIP: macOS URL delivery requires Darwin"
  exit 0
fi
package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_dir="$(mktemp -d)"
trap 'rm -r "$test_dir"' EXIT
xcrun clang++ -std=c++20 -O2 -fobjc-arc -framework Foundation \
  "$package_dir/src/native/macos/url_open_queue.test.mm" -o "$test_dir/test"
"$test_dir/test"
