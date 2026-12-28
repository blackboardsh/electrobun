#!/usr/bin/env bash
set -euo pipefail
if [[ "$(uname -s)" != Darwin ]]; then
  echo "SKIP: text drag and file drop require macOS"
  exit 0
fi
package_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/electrobun-text-drag.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
xcrun clang++ -std=c++20 -fobjc-arc -framework Cocoa \
  "$package_dir/src/native/macos/text_drag.test.mm" -o "$scratch/text-drag"
"$scratch/text-drag"
