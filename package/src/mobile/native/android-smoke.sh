#!/usr/bin/env bash
# Use a fresh, unlocked Android emulator, after the initial Spark smoke check.
set -euo pipefail

for slug in mobile-zig mobile-rust spark-mobile-notes spark-mobile-kitchen-sink spark-mobile-webview; do
  apk=(templates/"$slug"/build/dev-android/*.apk)
  [[ ${#apk[@]} == 1 && -s "${apk[0]}" ]]
  package=$(basename "${apk[0]}" .apk)
  adb install -r "${apk[0]}"
  adb shell am start -W -n "$package/dev.electrobun.mobile.MainActivity"
  pid=$(adb shell pidof "$package" | tr -d '\r')
  [[ "$pid" =~ ^[0-9]+$ ]]
  for _ in {1..30}; do
    if adb logcat --pid="$pid" -d -s ElectrobunSpark | grep -q 'Spark ready'; then break; fi
    sleep 1
  done
  adb logcat --pid="$pid" -d -s ElectrobunSpark | grep 'Spark ready'
  sleep 2
  adb exec-out screencap -p > "$slug.png"
  if [[ $slug == mobile-* ]]; then
    # The readiness signal follows language and UTF-8 round-trips through JNI.
    python3 - "$slug" <<'PY'
from PIL import Image, ImageChops
import subprocess, sys, time
slug = sys.argv[1]
a = Image.open(slug + '.png').convert('RGB')
color = (157,81,0) if slug == 'mobile-zig' else (172,64,32)
rows = [y for y in range(a.height) if max(abs(i-j) for i,j in zip(a.getpixel((a.width//4,y)),color)) < 12]
assert rows and rows[-1] - rows[0] > 45, 'Add button missing'
y = (rows[0]+rows[-1])//2
region = (a.width//4, max(0, rows[0]-a.width//2), a.width*3//4, rows[0]-1)
subprocess.run(['adb','shell','input','tap',str(a.width//2),str(y)],check=True)
time.sleep(1)
with open(slug + '-tapped.png','wb') as f:
    subprocess.run(['adb','exec-out','screencap','-p'],check=True,stdout=f)
b = Image.open(slug+'-tapped.png').convert('RGB')
assert ImageChops.difference(a.crop(region),b.crop(region)).getbbox(), 'Native counter did not update'
PY
  else
    bash package/src/mobile/android/templates-smoke.sh "${slug#spark-mobile-}"
  fi
  adb shell am force-stop "$package"
done
