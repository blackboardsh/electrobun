#!/usr/bin/env bash
# Invoke after Spark ready, with a fresh app install and the emulator in portrait.
set -euo pipefail
python3 - "${1:?expected notes, kitchen-sink, or webview}" <<'PY'
from io import BytesIO
from PIL import Image, ImageChops
from subprocess import check_call, check_output
from time import sleep
import sys

name = sys.argv[1]
def capture(step):
    data = check_output(['adb','exec-out','screencap','-p'])
    image = Image.open(BytesIO(data)).convert('RGB')
    image.save('spark-' + name + '-' + step + '.png')
    return image

def tap(x,y):
    check_call(['adb','shell','input','tap',str(x),str(y)])
    sleep(1)

initial = capture('initial')
w,h = initial.size
# Locate the rendered button rather than relying on a fixed emulator DPI or inset.
fraction,colors = {
    'notes': (.87, [(22,88,70)]),
    'kitchen-sink': (.21, [(48,70,109)]),
    'webview': (.80, [(231,237,218),(41,70,63)]),
}[name]
x = int(w*fraction)
def matches(pixel):
    return any(max(abs(u-v) for u,v in zip(pixel, rgb)) < 9 for rgb in colors)
rows = [y for y in range(h*2//3)
        if sum(matches(initial.getpixel((px,y))) for px in range(x-w//20,x+w//20,w//100)) >= 5]
assert rows, 'No button found in ' + name
y = rows[len(rows)//2]
if name == 'notes':
    tap(w//3,y)
    check_call(['adb','shell','input','text','Pocket'])
    sleep(1)
tap(x,y)
sleep(2)
after = capture('tapped')
if name == 'notes':
    # Adding a note replaces the empty-state card with a white note card.
    def card(image):
        return sum(min(image.getpixel((w//2,py))) > 248 for py in range(y+w//5,min(y+w*3//5,h)))
    assert card(after) - card(initial) > w//15, 'Typed note did not appear'
elif name == 'kitchen-sink':
    # No file -> Saved, in the header above the input.
    area = (w*2//3,max(0,y-w//2),w,y-w//8)
    assert ImageChops.difference(initial.crop(area),after.crop(area)).getbbox(), 'Save status did not change'
else:
    # Herbal switches to the active background after a WASM round trip.
    def count(image):
        return sum(matches(image.getpixel((x,py))) for py in rows)
    assert count(initial) - count(after) > w//20, 'Tea selection did not update'
PY
