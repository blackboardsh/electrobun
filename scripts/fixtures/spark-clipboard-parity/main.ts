// Run only on a disposable desktop. onReady fires after the primary UI mounts.
import {
  BrowserWindow, asset, clipboardReadImage, clipboardWriteImage, onReady, quit,
  size, window, writeFile, writeTextFile,
} from "electrobun"

export function start(): void {
  window("Spark clipboard diagnostic")
  size(360, 240)
  onReady("ready")
}

function finish(status: string): void {
  if (!writeTextFile("status", status)) unreachable()
  quit()
}

export function ready(): void {
  const bounds = BrowserWindow.primary().getContentBounds()
  const source = asset("red-blue.png")
  if (source.length != 71) return finish("missing 71-byte PNG fixture")
  if (!clipboardWriteImage(source)) return finish("clipboardWriteImage failed")
  const png = clipboardReadImage()
  if (!png) return finish("clipboardReadImage returned null")
  // Compare signature, IHDR tag and dimensions. The OS may re-encode pixels.
  if (png.length < 33) return finish("incomplete PNG header")
  for (let i = 0; i < 24; i++) {
    if (png[i] != source[i]) return finish("expected a 2x1 PNG")
  }
  if (!writeFile("returned.png", png)) return finish("could not save returned PNG")
  if (!bounds || bounds.x != 0 || bounds.y != 0 || !(bounds.width > 0 && bounds.height > 0))
    return finish("invalid primary window content bounds")
  finish("ok " + bounds.width.toString() + "x" + bounds.height.toString())
}
