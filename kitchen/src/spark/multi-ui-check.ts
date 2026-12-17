// Identical templates and identifiers, separate GPU UI engines. Exercise both
// model updates and native input state, then tear down and reuse a slot.
import { BrowserWindow, WindowEvent, setTimeout, quit, currentUIWindowId } from "electrobun"

const page = '<main><input id="draft" value={label}><input id="score" type="range" min="0" max="20" value={points}><button onclick={increment}>Add</button><b>{label} · {points}</b></main>'
const css = 'body { margin: 0; background: #14263c; color: white; } main { padding: 24px; } input { display: block; margin-bottom: 12px; width: 220px; } button { padding: 8px; background: #70ead0; }'
let first!: BrowserWindow
let second!: BrowserWindow
let attempts = 0
let phase = 0

export function start(): void {
  first = new BrowserWindow("One", 360, 260, "event")
  second = new BrowserWindow("Two", 360, 260, "event")
  if (first.uiMounted() || first.mountUI(page, css) || BrowserWindow.primary().mountUI(page)) unreachable()
  later()
}

export function event(id: i32, action: i32): void {
  const win = id == first.id ? first : second
  if (action == WindowEvent.Ready) {
    win.move(id == first.id ? 40 : 430, 100)
    if (!win.mountUI(page, css) || win.mountUI(page, css)) unreachable()
    if (!win.uiText("label", id == first.id ? "First" : "Second")) unreachable()
    if (!win.uiSignal("points", id == first.id ? 3 : 8)) unreachable()
  } else if (action == WindowEvent.Closed) {
    if (id != first.id || phase != 2 || first.uiMounted() || first.uiText("label", "stale")) unreachable()
    if (!second.uiMounted() || second.uiValue("draft") != "別の窓") unreachable()
    phase = 3
    first = new BrowserWindow("Replacement", 360, 260, "event")
    later()
  }
}

export function increment(): void {
  const id = currentUIWindowId()
  const win = id == first.id ? first : second
  if (!id || id != win.id || !win.uiSignal("points", 12)) unreachable()
}

function later(): void {
  if (++attempts > 100 || !setTimeout("poll", 60)) unreachable()
}

export function poll(): void {
  if (currentUIWindowId() != 0) unreachable()
  if (!first.uiMounted() || !second.uiMounted()) return later()
  if (phase == 0) {
    if (first.uiValue("draft") != "First" || second.uiValue("draft") != "Second") unreachable()
    if (first.uiValue("score") != "3" || second.uiValue("score") != "8") unreachable()
    if (!first.setUIValue("draft", "Edited") || !second.setUIValue("draft", "別の窓")) unreachable()
    if (!first.uiSignal("points", 12)) unreachable()
    phase = 1
    later()
  } else if (phase == 1) {
    if (first.uiValue("draft") != "Edited" || second.uiValue("draft") != "別の窓") unreachable()
    if (first.uiValue("score") != "12" || second.uiValue("score") != "8") unreachable()
    phase = 2
    first.close()
  } else if (phase == 3) {
    if (first.uiValue("draft") != "First" || second.uiValue("draft") != "別の窓") unreachable()
    quit()
  } else unreachable()
}
