import * as app from "electrobun"
import { testURL } from "./settings"

let request = 0

// A trap prevents the explicit success signal. Keep every check active even
// when the compiler elides built-in assert() calls.
function require(ok: bool): void {
  if (!ok) unreachable()
}

export function checkHost(): void {
  const primary = app.getPrimaryDisplay()
  if (!primary || !primary.isPrimary || primary.bounds.width <= 0 || primary.scaleFactor <= 0) unreachable()
  require(app.getAllDisplays().length > 0)
  require((app.updaterState() != null) == app.updaterAvailable())
  const rect = app.getWindowFrame()
  if (!rect || rect.width <= 0 || rect.height <= 0) unreachable()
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
