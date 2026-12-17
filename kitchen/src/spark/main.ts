import * as app from "electrobun"
import { setup, draw } from "./scene"
import { testURL, testViews } from "./settings"
import { checkHost, checkResponse, acknowledge, completeChecks } from "./checks"

const note = "scratchpad.txt"
const title = "Spark Kitchen"
const child = "About Spark Kitchen"
let paused = false
let ready = false
let testing = false

export function start(): void {
  if (testURL.length) {
    if (app.BuildConfig.channel != "dev" || app.BuildConfig.isPackaged) unreachable()
    if (app.BuildConfig.platform == "browser") {
      if (app.BuildConfig.arch != "wasm32" || app.BuildConfig.identifier.length) unreachable()
    } else if (!app.BuildConfig.identifier.length || !app.BuildConfig.name.length ||
        (app.BuildConfig.arch != "x64" && app.BuildConfig.arch != "arm64")) unreachable()
  }
  app.window(title)
  app.size(886, 604)
  app.onReady("mounted")
  app.onReopen("reopen")
  app.onOpenURL("receivedURL")
  app.tray("Show Spark Kitchen")
  app.trayItem("Inspect desktop", "inspect")
  app.setApplicationMenu('[{"label":"Kitchen","submenu":[{"label":"Workspace","action":"notes"},{"label":"Desktop","action":"controls"},{"label":"Inspector","action":"inspect"},{"label":"Quit","action":"exitApp"}]}]')
  setup()
  renderPlayback()
  app.text("color", "#75efd0")
  app.text("response", "")
  const fields = ["screens", "bounds", "cursor", "files", "formats", "release"]
  for (let i = 0; i < fields.length; i++) app.text(fields[i], "—")
  notes()
  status("Ready")
}

export function mounted(): void {
  ready = true
  if (testURL.length == 0) load()
}
export function reopen(): void { app.show(); app.focus() }
export function receivedURL(): void { status(app.openedURL()) }
export function exitApp(): void { app.quit() }

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  draw(dt, aspect, dx, dy, paused || pressed != 0)
  if (testURL.length && ready && !testing) {
    testing = true
    const cancelled = app.setTimeout("unexpected", 10)
    if (!cancelled) unreachable()
    app.clearTimeout(cancelled)
    interval = app.setInterval("tick", 10)
    if (!interval) unreachable()
  }
}
let interval = 0
let ticks = 0
export function unexpected(): void { unreachable() }
export function tick(): void {
  if (++ticks == 1) return
  if (ticks != 2) unreachable()
  app.clearInterval(interval)
  if (!app.setTimeout("runChecks", 20)) unreachable()
}
export function runChecks(): void { checkHost() }
export function checked(id: i32): void {
  checkResponse(id)
  deadline = app.setTimeout("childDeadline", 30000)
  if (!deadline) unreachable()
  about()
}
export function acknowledged(id: i32): void { acknowledge(id) }

function status(message: string): void { app.text("status", message.slice(0, 86)) }
function renderPlayback(): void {
  app.trayCheckbox("Pause scene", "toggle", paused)
  app.text("playback", paused ? "Resume" : "Pause")
}
export function toggle(): void { paused = !paused; renderPlayback() }
function tab(index: i32): void {
  app.signal("workspace", index == 0 ? 1 : 0)
  app.signal("desktop", index == 1 ? 1 : 0)
  app.signal("diagnostics", index == 2 ? 1 : 0)
  app.signal("hideNotes", index != 0 ? 1 : 0)
  app.signal("hideDesktop", index != 1 ? 1 : 0)
  app.signal("hideInspector", index != 2 ? 1 : 0)
}
export function notes(): void { tab(0) }
export function controls(): void { tab(1) }
export function inspect(): void {
  const display = app.getPrimaryDisplay()
  const bounds = app.getWindowFrame()
  const pointer = app.getCursorScreenPoint()
  app.text("screens", app.getAllDisplays().length.toString() + (display ? "   ·   " + dimensions(display.bounds) + " primary" : ""))
  app.text("bounds", bounds ? dimensions(bounds) : "Unavailable")
  app.text("cursor", pointer ? i32(pointer.x).toString() + ", " + i32(pointer.y).toString() : "Outside desktop")
  app.text("files", app.listFiles().length.toString())
  app.text("formats", app.clipboardFormats().length.toString())
  const update = app.updaterState()
  app.text("release", update ? update.channel + " " + update.version : "Unavailable")
  tab(2)
  status(app.isVisible() ? "Window visible" : "Window hidden")
}
function dimensions(r: app.Rect): string {
  return i32(r.width).toString() + " × " + i32(r.height).toString()
}

export function save(): void {
  status(app.writeTextFile(note, app.value("draft")) ? "Note saved" : "Could not save note")
}
function populate(path: string): void {
  const body = app.readTextFile(path)
  if (body == null) return status("Could not read the file")
  if (String.UTF8.byteLength(body) > 8192) return status("Choose a note up to 8 KiB")
  app.setValue("draft", body)
  status("Note loaded")
}
export function load(): void {
  if (app.fileExists(note)) populate(note)
  else status("No saved note")
}
export function discard(): void {
  app.showMessageBox("Delete saved note?", "This removes the saved copy. Your draft stays open.", "Delete,Cancel", "confirm")
}
export function confirm(index: i32): void {
  if (index == 0) status(app.removeFile(note) ? "Saved note deleted" : "Could not delete saved note")
}
export function choose(): void { app.openFileDialog("chosen", "txt,md") }
export function chosen(): void {
  const path = app.dialogPath()
  if (path.length) populate(path)
}
export function copy(): void {
  app.clipboardWriteText(app.value("draft"))
  status("Copied")
}
export function paste(): void { app.setValue("draft", app.clipboardReadText()) }
export function sample(): void { app.setValue("draft", String.UTF8.decode(app.asset("sentinel.txt").buffer)) }

let pending = 0
export function request(): void {
  if (pending != 0) return
  pending = app.httpRequest("GET", app.value("url"), "received")
  app.text("response", pending ? "Requesting…" : "Enter a valid HTTPS URL")
}
export function received(id: i32): void {
  const code = app.httpStatus(id)
  const size = app.httpBytes(id).length
  app.httpRelease(id)
  pending = 0
  app.text("response", code ? "HTTP " + code.toString() + "   ·   " + size.toString() + " bytes" : "Request failed")
}

export function middle(): void { app.center() }
export function expand(): void { app.maximize() }
export function reset(): void { app.restore() }
export function full(): void { app.fullscreen(!app.isFullscreen()) }
export function rename(): void {
  const name = app.value("draft")
  app.setTitle(name.length ? name.slice(0, 50) : title)
}
// The acceptance runner also requires both HTTP acknowledgements. Stop the
// test before the process watchdog if window lifecycle events stop arriving.
export function childDeadline(): void {
  if (!testURL.length) return
  deadline = 0
  app.quit()
}
let deadline = 0
let aboutWindow: app.BrowserWindow | null = null
let aboutView: app.BrowserView | null = null
let closing = false
let enlarged = false
let waitingForReply = false
let checkingMarkup = false

export function about(): void {
  const current = aboutWindow
  if (current) {
    if (!closing) {
      current.show()
      current.focus()
    }
    return
  }
  const win = new app.BrowserWindow(child, 500, 390, "childEvent")
  if (win.id <= 0) {
    if (testURL.length) unreachable()
    status("Could not create child window")
    return
  }
  aboutWindow = win
  status("Opening child window…")
}

export function childEvent(id: i32, event: i32): void {
  const win = aboutWindow
  if (!win || id != win.id) return
  if (event == app.WindowEvent.Ready && !closing) {
    const frame = win.getFrame()
    if (testURL.length) {
      if (!win.exists() || !frame || frame.width <= 0 || frame.height <= 0) unreachable()
    }
    const view = new app.BrowserView(id, "views://mainview/about.html", "pageEvent")
    if (!view.id) {
      if (testURL.length) unreachable()
      status("Child page unavailable")
      win.close()
      return
    }
    aboutView = view
  } else if (event == app.WindowEvent.Closed) {
    if (testURL.length) {
      if (!deadline || !closing || win.exists() || aboutView != null || !app.getWindowFrame()) unreachable()
      app.clearTimeout(deadline)
      deadline = 0
      completeChecks()
    }
    aboutView = null
    aboutWindow = null
    enlarged = false
    closing = false
    waitingForReply = false
    status("Child closed")
  }
}

export function pageEvent(id: i32): void {
  const view = aboutView
  if (!view || id != view.id || closing) return
  const event = app.BrowserView.eventName(id)
  if (event == "error") {
    if (testURL.length) unreachable()
    status("Could not load the child page")
    return
  }
  if (event == "dom-ready") {
    status("Child page ready")
    if (!testURL.length) return
    if (!view.exists()) unreachable()
    if (testViews) {
      waitingForReply = true
      if (!view.sendMessage("Kitchen · 東京")) unreachable()
      return
    }
  } else if (event == "message") {
    const data = app.BrowserView.eventDetail(id)
    if (!testURL.length) {
      status("Reply from child · " + data)
      return
    }
    if (!waitingForReply) unreachable()
    if (!checkingMarkup) {
      if (data != "Received Kitchen · 東京") unreachable()
      checkingMarkup = true
      if (!view.setHTML("<body><p id='reply'>Inline · 東京</p></body>")) unreachable()
      if (!view.executeJavascript("window.Spark.postMessage(document.getElementById('reply').textContent)")) unreachable()
      return
    }
    if (data != "Inline · 東京") unreachable()
    checkingMarkup = false
    waitingForReply = false
  } else return

  // The host queues native view removal. Wait for confirmation before
  // closing its window so window teardown cannot mask a broken remove().
  closing = true
  if (!view.remove()) unreachable()
  if (!app.setTimeout("awaitRemoval", 25)) unreachable()
}

export function awaitRemoval(): void {
  const view = aboutView
  const win = aboutWindow
  if (!view || !win || !win.exists()) { unreachable(); return }
  if (view.exists()) {
    if (!app.setTimeout("awaitRemoval", 25)) unreachable()
    return
  }
  aboutView = null
  win.close()
}

export function dismiss(): void {
  const win = aboutWindow
  if (win && !closing) {
    closing = true
    win.close()
  }
}

export function zoomChild(): void {
  const view = aboutView
  if (!view || closing) { status("Open the child window first"); return }
  if (!view.setPageZoom(enlarged ? 1.0 : 1.25)) { status("Zoom unavailable"); return }
  enlarged = !enlarged
  status(enlarged ? "Child zoom 125%" : "Child zoom 100%")
}

export function sendNote(): void {
  const view = aboutView
  if (!view || closing) { status("Open the child window first"); return }
  if (!isDefined(SPARK_NATIVE)) { status("Page messaging requires a native build"); return }
  const note = app.value("draft")
  if (!view.sendMessage(note.length ? note.slice(0, 100) : "Hello from Spark")) status("Messaging unavailable")
}
export function menu(): void {
  app.showContextMenu('[{"label":"Toggle playback","action":"toggle"},{"label":"Center window","action":"middle"},{"label":"About","action":"about"}]')
}
export function message(): void { app.showMessageBox(title, "Pause the scene?", "Pause,Cancel", "answered") }
export function answered(index: i32): void {
  if (index == 0 && !paused) toggle()
  status(index == 0 ? "Paused" : "Cancelled")
}
export function notice(): void { app.notify(title, "Your scene is " + (paused ? "paused." : "running.")) }
export function pick(): void { app.sampleColor("picked") }
export function picked(rgb: i32): void {
  if (rgb >= 0) app.text("color", "#" + ("000000" + rgb.toString(16)).slice(-6))
}
