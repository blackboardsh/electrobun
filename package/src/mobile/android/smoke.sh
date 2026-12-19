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
    # BACK does not dismiss this system dialog on API 35. Close the
    # unresponsive Pixel Launcher only on the disposable CI emulator.
    if [[ "${GITHUB_ACTIONS:-}" == true && "$focused" == *"Application Not Responding: com.google.android.apps.nexuslauncher}"* ]]; then
      adb -e shell am force-stop com.google.android.apps.nexuslauncher
    fi
  elif [[ "$focused" == *dev.electrobun.spark.mobile/dev.electrobun.mobile.MainActivity* ]]; then
    break
  fi
  sleep 2
done
adb exec-out screencap -p > spark-initial.png
# Locate the actual button centers across densities and system inset sizes.
read -r x y reset < <(python3 - <<'PY'
from PIL import Image
a = Image.open('spark-initial.png').convert('RGB')
def center(rgb):
    rows = [y for y in range(a.height//2) if max(abs(u-v) for u,v in zip(a.getpixel((a.width//4,y)),rgb)) < 12]
    assert rows, 'Missing Spark button or a dialog is covering the app'
    # The badge text shares the button color. Select the tallest solid band.
    from itertools import groupby
    bands = [[row for _,row in group] for _,group in groupby(enumerate(rows), lambda pair: pair[1]-pair[0])]
    band = max(bands, key=len)
    assert len(band) > a.width//12, 'Incomplete button'
    return (band[0]+band[-1])//2
print(a.width//2, center((102,58,207)), center((232,225,255)))
PY
)
adb shell input tap "$x" "$y"
sleep 3
adb exec-out screencap -p > spark-tapped.png
adb shell input tap "$x" "$reset"
sleep 3
adb exec-out screencap -p > spark-reset.png
python3 - "$y" <<'PY'
import sys
from PIL import Image, ImageChops
y = int(sys.argv[1])
a,b,c = [Image.open('spark-' + name + '.png').convert('RGB') for name in ('initial','tapped','reset')]
region = (a.width//3, y-a.width//20, a.width*2//3, y+a.width//20)
assert ImageChops.difference(a.crop(region), b.crop(region)).getbbox(), 'Tap did not change the counter'
assert not ImageChops.difference(a.crop(region), c.crop(region)).getbbox(), 'Reset did not restore the counter'
PY
