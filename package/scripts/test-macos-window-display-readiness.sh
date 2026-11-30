#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "SKIP: macOS display readiness native test requires Darwin"
  exit 0
fi

package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_binary="$(mktemp -t electrobun-display-readiness-test.XXXXXX)"
trap 'rm -f "$test_binary"' EXIT

xcrun clang -std=c11 -O2 -Wall -Wextra -Werror \
  "$package_dir/src/native/macos/window_display_readiness.test.c" \
  -o "$test_binary"
"$test_binary"
