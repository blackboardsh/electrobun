"""Extend the Apache-2.0 Roboto subset with original GPU UI mask and check glyphs.

Run with fonttools 4.60.2 after regenerating the Latin/Greek subset. Append
outlines to preserve glyph IDs used by existing renderer fixtures.
"""
from pathlib import Path

from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import TTFont

path = Path(__file__).with_name("Roboto-Subset.ttf")
font = TTFont(path, recalcTimestamp=False)
assert font["head"].unitsPerEm == 2048


def append(code, width, pen):
    if code in font.getBestCmap():
        return
    glyph = pen.glyph()
    name = f"uni{code:04X}"
    font["glyf"][name] = glyph
    glyph.recalcBounds(font["glyf"])
    font["hmtx"][name] = (width, glyph.xMin)
    for table in font["cmap"].tables:
        if table.isUnicode():
            table.cmap[code] = name


# Center the circle vertically at half the x-height.
pen = TTGlyphPen(None)
pen.moveTo((544, 861))
pen.qCurveTo((864, 861), (864, 541))
pen.qCurveTo((864, 221), (544, 221))
pen.qCurveTo((224, 221), (224, 541))
pen.qCurveTo((224, 861), (544, 861))
pen.closePath()
append(0x2022, 1088, pen)

pen = TTGlyphPen(None)
pen.moveTo((112, 631))
for point in [(253, 775), (620, 406), (1432, 1344), (1584, 1212), (630, 110)]:
    pen.lineTo(point)
pen.closePath()
append(0x2713, 1696, pen)

font["OS/2"].recalcUnicodeRanges(font)
font.save(path)
