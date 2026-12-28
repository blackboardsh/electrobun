#!/usr/bin/env bash
# No desktop, portal installation, or changes to the user's settings.
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror -pthread system_appearance_test.cpp \
    -o "$work/check" $(pkg-config --cflags --libs gio-2.0)
cd "$work"
cat > test.gschema.xml <<'SCHEMAS'
<schemalist>
  <schema id="org.gnome.desktop.interface" path="/org/gnome/desktop/interface/">
    <key name="color-scheme" type="s"><default>'default'</default></key>
    <key name="enable-animations" type="b"><default>true</default></key>
  </schema>
  <schema id="org.gnome.desktop.a11y.interface" path="/org/gnome/desktop/a11y/interface/">
    <key name="high-contrast" type="b"><default>false</default></key>
  </schema>
</schemalist>
SCHEMAS
glib-compile-schemas --strict .
export HOME="$work" XDG_RUNTIME_DIR="$work" GSETTINGS_SCHEMA_DIR="$work" GSETTINGS_BACKEND=memory
export XDG_CURRENT_DESKTOP=Other G_DEBUG=fatal-warnings
unset DBUS_SESSION_BUS_ADDRESS
./check unsupported
XDG_CURRENT_DESKTOP=ubuntu:GNOME ./check desktop
dbus-run-session -- bash -ec '
    ./check unsupported
    ./check serve &
    pid=$!
    trap "kill $pid; wait $pid || true" EXIT
    gdbus wait --session --timeout 5 org.freedesktop.portal.Desktop
    ./check portal
'
