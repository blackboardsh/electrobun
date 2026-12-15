import {
  window, tray, transparent, alwaysOnTop, size, shortcut, show, hide,
  sampleColor, clipboardWriteText, openWindow, text,
} from "electrobun"

let hex = "", rgb = "", rgba = "", hsl = ""

export function start(): void {
  window("Color Picker")
  tray("Show Color Picker")
  size(512, 336)
  transparent(true)
  alwaysOnTop(true)
  shortcut("CommandOrControl+Shift+C", "pick")
  setColor(0x6642c7)
}

export function dismiss(): void { hide() }
export function image(): void { openWindow("Sample image", "views://mainview/index.html") }
export function pick(): void { sampleColor("picked") }
export function picked(color: i32): void {
  if (color < 0) return
  setColor(color)
  show()
}

function setColor(color: i32): void {
  const r = color >> 16, g = (color >> 8) & 255, b = color & 255
  const channels = r.toString() + ", " + g.toString() + ", " + b.toString()
  const high = max(r,max(g,b)), low = min(r,min(g,b))
  const delta = f64(high - low)
  const light = f64(high + low) / 510
  const saturation = delta ? delta / (255 * (1 - Math.abs(2 * light - 1))) : 0
  let hue: f64 = 0
  if (delta > 0) {
    if (high == r) hue = (g - b) / delta
    else if (high == g) hue = (b - r) / delta + 2
    else hue = (r - g) / delta + 4
  }

  hex = "#" + color.toString(16).padStart(6, "0").toUpperCase()
  rgb = "rgb(" + channels + ")"
  rgba = "rgba(" + channels + ", 1)"
  hsl = "hsl(" + (i32(Math.round(hue * 60 + 360)) % 360).toString()
    + ", " + i32(Math.round(saturation * 100)).toString()
    + "%, " + i32(Math.round(light * 100)).toString() + "%)"
  text("hex", hex)
  text("rgb", rgb)
  text("rgba", rgba)
  text("hsl", hsl)
  text("hint", "Click a value to copy")
}

function copy(value: string): void {
  clipboardWriteText(value)
  text("hint", "Copied " + value)
}
export function copyHex(): void { copy(hex) }
export function copyRGB(): void { copy(rgb) }
export function copyRGBA(): void { copy(rgba) }
export function copyHSL(): void { copy(hsl) }
