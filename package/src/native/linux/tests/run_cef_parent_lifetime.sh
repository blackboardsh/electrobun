#!/usr/bin/env bash
# Pass the Linux release dist directory. Use the staged CEF wrapper and a
# private X server so this test cannot move or minimize a user's windows.
set -euo pipefail
dist="$(realpath "${1:?pass the package/dist directory}")"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
cd "$(dirname "$0")"
mkdir "$work/Resources"
ln -s "$dist/cef" "$work/cef"
# Keep fake Dawn beside this executable only. The staged devkit is untouched.
case "$(uname -m)" in
    x86_64) arch=x64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) echo "Unsupported Linux architecture" >&2; exit 1 ;;
esac
"${CXX:-c++}" -std=c++20 -Wall -Wextra -Werror -fPIC -shared \
    -I"../../../../vendors/wgpu/linux-$arch/include" wgpu_cube_fixture.cpp \
    -pthread $(pkg-config --cflags --libs glib-2.0 x11) -o "$work/libwebgpu_dawn.so"
"${CXX:-c++}" -std=c++20 -Wall -Wextra -Werror cef_parent_lifetime_test.cpp \
    -pthread ../../shared/pending_resize_queue_test.cpp \
    "$work/libwebgpu_dawn.so" "$dist/libNativeWrapper_cef.so" -Wl,--allow-shlib-undefined \
    $(pkg-config --cflags --libs gtk+-3.0 x11) -o "$work/check"
cd "$work"
# Exercise desktop animation changes in memory even on minimal Xvfb hosts.
cat > motion.gschema.xml <<'SCHEMA'
<schemalist>
  <schema id="org.gnome.desktop.interface" path="/org/gnome/desktop/interface/">
    <key name="enable-animations" type="b"><default>true</default></key>
  </schema>
</schemalist>
SCHEMA
glib-compile-schemas --strict .
# Exercise the real wrapper through a long installed path with a UTF-8 name.
deep="$PWD"
for ((i=0; i<11; i++)); do deep+="/$(printf '%0100d' "$i")"; done
mkdir -p "$deep"
ln ./check "$deep/Unicode α host"
env LD_LIBRARY_PATH="$dist:$dist/cef" LD_PRELOAD="$dist/cef/libcef.so" \
    "$deep/Unicode α host" --check-executable
timeout 60s dbus-run-session -- xvfb-run -a -s '-screen 0 800x600x24 -noreset' \
    env G_DEBUG=fatal-warnings NO_AT_BRIDGE=1 GSETTINGS_BACKEND=memory XMODIFIERS=@im=none \
    HOME="$work" GSETTINGS_SCHEMA_DIR="$work" \
    LD_LIBRARY_PATH="$dist:$dist/cef" LD_PRELOAD="$dist/cef/libcef.so" ./check
