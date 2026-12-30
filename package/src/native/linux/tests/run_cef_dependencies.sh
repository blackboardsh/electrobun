#!/usr/bin/env bash
# Probe the staged CEF wrapper with immediate binding, before starting a UI.
set -euo pipefail
root="$(realpath "${1:?pass the staged Linux kit directory}")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
for name in libwebkit2gtk-4.1.so.0 libjavascriptcoregtk-4.1.so.0 libayatana-appindicator3.so.1; do
    : > "$work/$name"
done
"${CXX:-c++}" -std=c++17 -Wall -Werror -I"$(dirname "$0")/../../shared" -x c++ - -ldl -o "$work/check" <<'CPP'
#include "session_network.h"
#include <cassert>
#include <cstdio>
#include <dlfcn.h>
int main() {
    auto* module = dlopen("libNativeWrapper_cef.so", RTLD_NOW | RTLD_LOCAL);
    if (!module) std::fprintf(stderr, "%s\n", dlerror());
    assert(module);
    // Proxy installation is WebKit-only. Missing WebKit should return
    // unsupported without dereferencing any absent imports.
    using Install = unsigned (*)(const char*, const char*, const ElectrobunNetworkRule*, unsigned, unsigned, ElectrobunNetworkHit);
    auto install = reinterpret_cast<Install>(dlsym(module, "installSessionNetwork"));
    assert(install && install("test", "http://localhost:8080", nullptr, 0, 0, nullptr) == 1);
    assert(!dlopen("libwebkit2gtk-4.1.so.0", RTLD_NOLOAD | RTLD_NOW));
    assert(!dlopen("libjavascriptcoregtk-4.1.so.0", RTLD_NOLOAD | RTLD_NOW));
    assert(!dlopen("libayatana-appindicator3.so.1", RTLD_NOLOAD | RTLD_NOW));
}
CPP
LD_LIBRARY_PATH="$work:$root:$root/cef" LD_PRELOAD="$root/cef/libcef.so" "$work/check"
