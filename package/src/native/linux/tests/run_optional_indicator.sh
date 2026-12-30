#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Simulate a partial install missing getters. The API must fail atomically.
echo 'void app_indicator_new(void) {}' | cc -shared -fPIC -x c - -o "$work/libayatana-appindicator3.so.1"
"${CXX:-c++}" -std=c++17 -Wall -Werror -I.. $(pkg-config --cflags ayatana-appindicator3-0.1) \
  -x c++ - -ldl -o "$work/check" <<'CPP'
#include "indicator_api.h"
#include <cassert>
int main(int argc, char**) {
    const auto& api = electrobun::tray::indicatorApi();
    assert((api.app_indicator_new != nullptr) == (argc == 1));
    assert((api.app_indicator_get_menu != nullptr) == (argc == 1));
    assert((api.app_indicator_get_icon != nullptr) == (argc == 1));
}
CPP
"$work/check"
LD_LIBRARY_PATH="$work" "$work/check" partial
