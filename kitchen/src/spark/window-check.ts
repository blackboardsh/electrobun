// Standalone windows intentionally share a title and have no primary GPU UI.
// Completion requires real window callbacks, never a timer-only success path.
import { BrowserWindow, listWindowIds, WindowOptions, WindowEvent, setTimeout, quit, requestQuit, onQuitRequested, setExitOnLastWindowClosed, captureScreenRegion } from "electrobun"

let first!: BrowserWindow
let second!: BrowserWindow
let firstReady = false
let secondReady = false
let closing = false
let attempts = 0

export function start(): void {
  if (captureScreenRegion(0, 0, 0, 1) != null) unreachable()
  setExitOnLastWindowClosed(true)
  onQuitRequested("beforeExit")
  const guard = new WindowOptions()
  guard.deferClose = true
  first = new BrowserWindow("Inspector", 300, 240, "changed", guard)
  const options = new WindowOptions()
  options.hidden = true
  options.activate = false
  options.resizable = false
  second = new BrowserWindow("Inspector", 310, 250, "changed", options)
  options.titleBarStyle = "invalid"
  if (new BrowserWindow("Invalid", 300, 240, "", options).id >= 0) unreachable()
  if (first.id <= 0 || second.id <= 0 || first.id == second.id) unreachable()
  if (new BrowserWindow("Invalid", 0, 0).id >= 0) unreachable()
  const pending = listWindowIds()
  if (!pending || pending.length != 0) unreachable()
}

export function changed(id: i32, event: i32): void {
  if (event == WindowEvent.Ready) {
    if (id == first.id) firstReady = true
    if (id == second.id) secondReady = true
    if (firstReady && secondReady) {
      if (BrowserWindow.primary().exists()) unreachable()
      const open = listWindowIds()
      if (!open || open.length != 2 || open[0] != first.id || open[1] != second.id) unreachable()
      first.setTitle("First")
      first.resize(480, 300)
      first.move(80, 80)
      second.center()
      if (second.isVisible()) unreachable()
      if (!setTimeout("checkLayout", 40)) unreachable()
    }
  } else if (event == WindowEvent.CloseRequested) {
    if (closing || id != first.id || !first.exists()) unreachable()
    closing = true
    first.close()
  } else if (event == WindowEvent.Closed) {
    if (!closing || id != first.id || first.exists() || first.getFrame() || !second.exists()) unreachable()
    const remaining = listWindowIds()
    if (!remaining || remaining.length != 1 || remaining[0] != second.id) unreachable()
    requestQuit()
  }
}

export function checkLayout(): void {
  const a = first.getFrame()
  const b = second.getFrame()
  if (!a || !b || a.width <= b.width || second.isVisible()) {
    if (++attempts > 100 || !setTimeout("checkLayout", 40)) unreachable()
    return
  }
  second.show()
  first.requestClose()
}

export function beforeExit(): void {
  if (!closing || first.exists() || !second.exists()) unreachable()
  onQuitRequested("")
  quit()
}
