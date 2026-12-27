#!/usr/bin/env bash
# Build only. Run the resulting test inside an isolated Linux environment.
set -euo pipefail
out="$(realpath -m "${2:?pass a scratch binary output directory}")"
cef="$(realpath "${3:?pass the CEF vendor directory}")"
mkdir -p "$out"
cd "$(dirname "$0")"
case "${1:-}" in
  standalone)
    "${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror -UNDEBUG \
      ../../shared/cef_viewport_png_test.cpp -o "$out/decoder"
    "${CXX:-c++}" -std=c++20 -UNDEBUG -I"$cef" cef_output_test.cpp \
      "$cef/build/libcef_dll_wrapper/libcef_dll_wrapper.a" -L"$cef/Release" \
      -lcef -pthread -ldl $(pkg-config --cflags --libs cairo x11) -o "$out/standalone"
    ;;
  *) echo "Expected standalone" >&2; exit 2 ;;
esac
