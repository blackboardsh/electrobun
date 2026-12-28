#!/usr/bin/env bash
# Build only. Run the resulting test inside an isolated Linux environment.
set -euo pipefail
out="$(realpath -m "${2:?pass a scratch binary output directory}")"
root="$(realpath "${3:?pass the CEF vendor or staged dist directory}")"
mkdir -p "$out"
cd "$(dirname "$0")"
case "${1:-}" in
  resources)
    "${CXX:-c++}" -std=c++20 -UNDEBUG -I"$root" cef_resources_test.cpp \
      "$root/build/libcef_dll_wrapper/libcef_dll_wrapper.a" \
      -L"$root/Release" -lcef -pthread -ldl -o "$out/resources"
    ;;
  standalone)
    cef="$root"
    "${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror -UNDEBUG \
      ../../shared/cef_output_bytes_test.cpp -o "$out/decoder"
    "${CXX:-c++}" -std=c++20 -UNDEBUG -I"$cef" cef_output_test.cpp \
      "$cef/build/libcef_dll_wrapper/libcef_dll_wrapper.a" -L"$cef/Release" \
      -lcef -pthread -ldl $(pkg-config --cflags --libs cairo x11) -o "$out/standalone"
    ;;
  wrapper)
    "${CXX:-c++}" -std=c++20 -UNDEBUG -Wall -Wextra -Werror cef_output_wrapper_test.cpp \
      -pthread -L"$root" -lNativeWrapper_cef -Wl,--allow-shlib-undefined \
      $(pkg-config --cflags --libs gtk+-3.0 cairo x11) -o "$out/wrapper"
    ;;
  *) echo "Expected resources, standalone or wrapper" >&2; exit 2 ;;
esac
