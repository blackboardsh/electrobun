// Three system webviews and no GPU UI. Drive the same DOM handlers as a user.
import { BrowserWindow, BrowserView, WindowEvent, Rect, setTimeout, quit } from "electrobun"

let shell!: BrowserWindow
let chrome!: BrowserView
let a!: BrowserView
let b!: BrowserView
let active!: BrowserView
let ready = 0
let phase = 0

export function start(): void {
  shell = new BrowserWindow("Web chrome", 520, 360, "changed")
}
export function changed(id: i32, event: i32): void {
  if (event != WindowEvent.Ready) return
  if (BrowserWindow.primary().exists()) unreachable()
  chrome = new BrowserView(id, "views://mainview/chrome.html", "page")
}
function tab(url: string): BrowserView {
  const view = new BrowserView(shell.id, url, "page", "persist:default", false)
  if (!view.setFrame(0, 48, 480, 250)) unreachable()
  return view
}
export function page(id: i32): void {
  const event = BrowserView.eventName(id)
  if (event == "dom-ready") {
    if (id == chrome.id) {
      a = tab("views://mainview/tab-a.html")
      b = tab("views://mainview/tab-b.html")
      if (!b.setHidden(true)) unreachable()
      active = a
      return
    }
    ready |= id == a.id ? 1 : id == b.id ? 2 : 0
    if (ready == 3 && !chrome.sendMessage("toggle")) unreachable()
    return
  }
  if (event != "message" || id != chrome.id) return
  const data = BrowserView.eventDetail(id)
  if (phase == 2) {
    if (data != "b" || !a.setHidden(true) || !b.setHidden(false)) unreachable()
    active = b
    phase++
    if (!chrome.sendMessage("toggle")) unreachable()
    return
  }
  const open = phase == 0 || phase == 3
  if (open) {
    if (data != "mask,24,0,180,112") unreachable()
    const p = data.split(",")
    if (!active.setMask([new Rect(parseInt(p[1]), parseInt(p[2]), parseInt(p[3]), parseInt(p[4]))])) unreachable()
  } else if (data != "close" || !active.clearMask()) unreachable()
  shell.setTitle("Web chrome: " + (open ? "open " : "closed ") + (active.id == a.id ? "A" : "B"))
  phase++
  if (!setTimeout("advance", 900)) unreachable()
}
export function advance(): void {
  if (phase == 5) { quit(); return }
  if (!chrome.sendMessage(phase == 2 ? "b" : "menu")) unreachable()
}
