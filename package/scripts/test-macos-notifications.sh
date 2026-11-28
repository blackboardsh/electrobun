#!/usr/bin/env bash
set -euo pipefail
if [[ "$(uname -s)" != Darwin ]]; then
  echo "SKIP: macOS notifications require Darwin"
  exit 0
fi
package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_binary="$(mktemp -t electrobun-notifications-test.XXXXXX)"
trap 'rm -f "$test_binary"' EXIT
xcrun clang++ -std=c++20 -fobjc-arc -fblocks \
  -framework Foundation -framework UserNotifications \
  "$package_dir/src/native/macos/notifications.test.mm" -o "$test_binary"
"$test_binary"

# Verify that the core retains delegate JSON until Bun/Cottontail acknowledges
# its asynchronous FFI callback, rather than retaining a borrowed NSString.
"$package_dir/vendors/zig/zig" test "$package_dir/src/core/main.zig" \
  "$package_dir/src/core/updater_spawn.c" -lc --test-filter 'notification callback owns'
