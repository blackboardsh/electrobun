#!/bin/bash
set -eu
cd "$(dirname "$0")"
v="$VENDORS"
xcrun --sdk macosx clang++ -mmacosx-version-min=14 -O2 -fobjc-arc -fno-objc-msgsend-selector-stubs \
 -I"$v/cef" -I"$v/wgpu/macos-arm64/include" -std=c++20 ../../native/macos/nativeWrapper.mm ../../native/shared/webview_html.cpp \
 "$v/zig-asar/libasar.dylib" -framework Cocoa -framework WebKit -framework QuartzCore \
 -framework Metal -framework MetalKit -framework UserNotifications -framework Carbon -framework IOKit \
 -F"$v/cef/Release" -weak_framework 'Chromium Embedded Framework' \
 -L"$v/cef/build/libcef_dll_wrapper" -lcef_dll_wrapper -stdlib=libc++ -shared \
 -install_name @executable_path/libNativeWrapper.dylib -Wl,-rpath,@executable_path -o "$1"
