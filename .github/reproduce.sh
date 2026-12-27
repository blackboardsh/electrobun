#!/bin/bash
set -euo pipefail
out="$PWD/outcome"
mkdir -p "$out"
openbox > "$out/openbox.log" 2>&1 &
wm=$!
dunst > "$out/dunst.log" 2>&1 &
notif=$!
gdbus wait --session --timeout 10 org.freedesktop.Notifications
trap 'kill $wm $notif 2>/dev/null || true' EXIT
node --test package/scripts/test-linux-cef-lifecycle.test.mjs
for i in 1 2 3;do
  node package/scripts/test-linux-cef-lifecycle.mjs kitchen 2>&1 |tee "$out/run-$i.log"
done
