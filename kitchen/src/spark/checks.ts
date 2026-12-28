import * as app from "electrobun"
import { disposableClipboard, testURL } from "./settings"

let request = 0

// A trap prevents the explicit success signal. Keep every check active even
// when the compiler elides built-in assert() calls.
function require(ok: bool): void {
  if (!ok) unreachable()
}

// The desktop may re-encode the PNG. Check the decoded, ordered RGBA pixels.
function checkClipboardImage(): void {
  const source = app.asset("red-blue.png")
  require(source.length == 71)
  const png = app.clipboardWriteImage(source) ? app.clipboardReadImage() : null
  app.clipboardClear()
  require(png !== null)
  const image = app.NativeImage.decode(png!)
  const info = image.info()
  const rgba = new Uint8Array(8)
  const count = image.copyTo(rgba, app.ImageFormat.RGBA)
  const closed = image.close()
  require(closed == app.ImageStatus.Ok && count == 8)
  require(info !== null && info.width == 2 && info.height == 1)
  require(rgba[0] == 255 && rgba[1] == 0 && rgba[2] == 0 && rgba[3] == 255)
  require(rgba[4] == 0 && rgba[5] == 0 && rgba[6] == 255 && rgba[7] == 255)
}

export function checkHost(): void {
  const primary = app.getPrimaryDisplay()
  if (!primary || !primary.isPrimary || primary.bounds.width <= 0 || primary.scaleFactor <= 0) unreachable()
  require(app.getAllDisplays().length > 0)
  require((app.updaterState() != null) == app.updaterAvailable())
  const rect = app.getWindowFrame()
  const content = app.BrowserWindow.primary().getContentBounds()
  require(rect !== null && rect.width > 0 && rect.height > 0 &&
    content !== null && content.x == 0 && content.y == 0 &&
    content.width > 0 && content.width <= rect.width && content.height > 0 && content.height <= rect.height)
  if (disposableClipboard) checkClipboardImage()
  require(String.UTF8.decode(app.asset("sentinel.txt").buffer) == "Hello from the bundle!")
  require(app.asset("../sentinel.txt").length == 0)
  require(app.asset("absent").length == 0)

  const path = "kitchen-check.txt"
  const message = "Spark · 東京"
  require(!app.writeTextFile("../invalid.txt", message))
  require(app.writeTextFile(path, message))
  require(app.fileExists(path))
  require(app.listFiles().includes(path))
  require(app.readTextFile(path) == message)
  const bytes = new Uint8Array(3)
  bytes[1] = 255
  require(app.writeFile(path, bytes))
  const read = app.readFile(path)
  if (!read || read.length != 3 || read[0] != 0 || read[1] != 255 || read[2] != 0) unreachable()
  require(app.removeFile(path))
  require(!app.fileExists(path) && app.readFile(path) == null)

  request = app.httpRequest("GET", testURL, "checked")
  require(request > 0)
}

export function checkResponse(id: i32): void {
  require(id == request && app.httpStatus(id) == 200)
  require(app.httpText(id) == "spark-ok" && app.httpBytes(id).length == 8)
  app.httpRelease(id)
  // Field APIs are available here, outside the render callback.
  app.setValue("draft", "Crème brûlée")
  require(app.value("draft") == "Crème brûlée")
  app.setValue("draft", "")
  require(app.value("draft") == "")
}

export function completeChecks(): void {
  request = app.httpRequest("GET", testURL + "/passed", "acknowledged")
  require(request > 0)
}

export function acknowledge(id: i32): void {
  require(id == request && app.httpStatus(id) == 200)
  require(app.httpText(id) == "spark-ok")
  app.httpRelease(id)
  app.quit()
}
