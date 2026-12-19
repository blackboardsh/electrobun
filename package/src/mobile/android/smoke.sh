#!/usr/bin/env bash
set -euo pipefail
adb install -r "$1"
adb shell am force-stop dev.electrobun.spark.mobile
adb shell am start -W -n dev.electrobun.spark.mobile/dev.electrobun.mobile.MainActivity
pid=$(adb shell pidof dev.electrobun.spark.mobile | tr -d "\r")
for i in {1..45}; do
  if adb logcat --pid="$pid" -d -s ElectrobunSpark | grep -q 'Spark ready'; then break; fi
  sleep 1
done
adb logcat --pid="$pid" -d -s ElectrobunSpark | grep 'Spark ready'
sleep 2
# Cold boot on a busy hosted VM can leave Android's launcher ANR above
# the foreground activity. Dismiss only a launcher dialog, never app ANRs.
for i in {1..6}; do
  focused=$(adb shell dumpsys window | grep mCurrentFocus || true)
  echo "$focused"
  if [[ "$focused" == *"Not Responding"* && "$focused" == *launcher* ]]; then
    adb shell input keyevent BACK
  elif [[ "$focused" == *dev.electrobun.spark.mobile* ]]; then
    break
  fi
  sleep 2
done
adb exec-out screencap -p > spark-initial.png
width=$(adb shell wm size | tail -1 | awk '{print $NF}' | cut -dx -f1)
density=$(adb shell wm density | tail -1 | awk '{print $NF}' | tr -d '\r')
adb shell input tap "$((width/2))" "$((density*182/160))"
sleep 3
adb exec-out screencap -p > spark-tapped.png
# Ignore the system status bar and the lower half of the phone.
python3 - <<'PY'
from PIL import Image, ImageChops
a,b = [Image.open('spark-' + name + '.png').convert('RGB') for name in ('initial','tapped')]
region = (0, a.height//9, a.width, a.height//2)
assert ImageChops.difference(a.crop(region), b.crop(region)).getbbox(), 'Tap did not change the counter'
PY
