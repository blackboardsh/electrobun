#!/usr/bin/env bash
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cef=${CEF_ROOT:-"$here/../../../../vendors/cef"}
cef=$(cd "$cef" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
"${CXX:-c++}" -std=c++20 -UNDEBUG -I"$cef" "$here/cef_resources_test.cpp" \
  "$cef/build/libcef_dll_wrapper/libcef_dll_wrapper.a" \
  -L"$cef/Release" -Wl,-rpath,"$scratch" -lcef -pthread -ldl -o "$scratch/probe"
ln -s "$cef/Resources/"* "$cef/Release/v8_context_snapshot.bin" "$scratch/"
# Isolate the entire CEF process tree, including background network activity.
timeout 35s xvfb-run -a bwrap --die-with-parent --unshare-net --unshare-pid \
  --ro-bind / / --dev /dev --proc /proc --bind "$scratch" "$scratch" --chdir "$scratch" \
  --ro-bind "$cef/Release/libcef.so" "$scratch/libcef.so" --setenv TMPDIR "$scratch" \
  --unsetenv WAYLAND_DISPLAY --unsetenv DBUS_SESSION_BUS_ADDRESS --setenv HOME "$scratch" --setenv XDG_RUNTIME_DIR "$scratch" \
  --setenv XDG_DATA_HOME "$scratch/data" --setenv XDG_CACHE_HOME "$scratch/cache" \
  --setenv XDG_CONFIG_HOME "$scratch/config" \
  "$scratch/probe" --ozone-platform=x11 --no-sandbox --disable-gpu --disable-dev-shm-usage --disable-background-networking \
  --password-store=basic --resources-dir-path="$cef/Resources" --locales-dir-path="$cef/Resources/locales"
