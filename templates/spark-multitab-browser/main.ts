import * as app from "electrobun"
import { prefersReducedMotion, surfaceHeight, surfaceWidth } from "electrobun/thunder"
import { drawSunset } from "./artwork"

// Geometry in logical pixels. Keep in sync with the two rows and menu in style.css.
const chromeHeight = 100
const menuWidth = 228
const menuHeight = 208
const homePage = "https://electrobun.dev/"
const randomPage = "https://en.wikipedia.org/wiki/Special:Random"
const primary = app.BrowserWindow.primary()
const tabs: Tab[] = []
let selected = 0
let offset = 0
let menuOpen = false
let pin = ""
let timeMs: f64 = 0
let paused = false
let reducedMotion = false

class Tab {
  view: app.BrowserView | null = null
  url: string = ""
  draft: string = ""
  loading: bool = false
}

export function start(): void {
  app.window("Tab Browser")
  app.size(1400, 900)
  tabs.push(new Tab())
  app.signal("menuClosed", 1)
  app.text("menuLabel", "Menu")
  error("")
  updateMotion()
  updateChrome()
  app.onReady("mounted")
}

export function mounted(): void {
  primary.onEvent("windowEvent")
}

export function windowEvent(id: i32, event: i32): void {
  if (event == app.WindowEvent.Resize) layout()
}

function updateMotion(): void {
  app.signal("paused", paused ? 1 : 0)
  app.text("motionLabel", paused ? "Play animation" : "Pause animation")
}

export function toggleMotion(): void {
  paused = !paused
  updateMotion()
}

// New tabs share the scene clock. Browsing a page does no scene work.
export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, down: i32): void {
  if (tabs[selected].view) return
  const reduce = prefersReducedMotion()
  if (reduce != reducedMotion) {
    reducedMotion = reduce
    paused = reducedMotion
    updateMotion()
  }
  const width = i32(surfaceWidth()), height = i32(surfaceHeight())
  if (width < 1 || height < 1) return
  if (!paused) timeMs += dt * 1000
  drawSunset(width, height, timeMs, paused)
}

function layout(): void {
  const view = tabs[selected].view
  if (!view) return
  const frame = primary.getContentBounds() || primary.getFrame()
  if (!frame) return
  const width = max(1, i32(frame.width))
  const height = max(1, i32(frame.height) - chromeHeight)
  view.setFrame(0, chromeHeight, width, height)
  if (!menuOpen) {
    view.clearMask()
  } else if (!view.setMask([new app.Rect(0, 0, menuWidth, menuHeight)])) {
    // On platforms without clipping support, dock the same menu beside the page.
    view.setFrame(menuWidth, chromeHeight, max(1, width - menuWidth), height)
  }
}

function hostName(url: string): string {
  return url.slice(8).split("/")[0].split("?")[0].split("#")[0]
}

function label(url: string): string {
  if (!url.length) return "New tab"
  const host = hostName(url)
  if (host == "en.wikipedia.org") return "Wikipedia"
  return host.startsWith("www.") ? host.slice(4) : host
}

function updateChrome(): void {
  offset = max(0, min(tabs.length - 3, selected - 1))
  for (let i = 0; i < 3; i++) {
    const index = offset + i
    const key = i.toString()
    const visible = index < tabs.length
    const title = visible ? label(tabs[index].url) : ""
    app.signal("hidden" + key, visible ? 0 : 1)
    app.signal("active" + key, index == selected ? 1 : 0)
    app.signal("local" + key, visible && !tabs[index].view ? 1 : 0)
    app.text("tab" + key, title)
    app.text("name" + key, "Tab " + (index + 1).toString() + " · " + title)
  }
  app.signal("count", tabs.length)
  app.text("counter", (selected + 1).toString() + " / " + tabs.length.toString())
  app.signal("hasPin", pin.length ? 1 : 0)
  app.text("pinLabel", pin.length ? "Open " + label(pin) : "Open pinned page")
  const tab = tabs[selected]
  const view = tab.view
  app.signal("startPage", view ? 0 : 1)
  app.signal("pinned", pin.length && tab.url == pin ? 1 : 0)
  app.signal("noBack", view && view.canGoBack() ? 0 : 1)
  app.signal("noForward", view && view.canGoForward() ? 0 : 1)
  app.signal("loading", tab.loading ? 1 : 0)
}

function error(message: string): void {
  app.signal("invalid", message.length > 0 ? 1 : 0)
  app.text("notice", message)
}

export function editAddress(): void {
  error("")
}

function displayTab(): void {
  const tab = tabs[selected]
  app.setValue("address", tab.draft)
  error("")
  layout()
  if (tab.view) {
    tab.view!.setHidden(false)
    tab.view!.focus()
  }
  updateChrome()
}

function activate(index: i32): void {
  if (index < 0 || index >= tabs.length) return
  hideMenu()
  const old = tabs[selected]
  old.draft = app.value("address")
  if (old.view && index != selected) old.view!.setHidden(true)
  selected = index
  displayTab()
}

// Route late results by view ID, including redirects in background tabs.
export function pageEvent(id: i32): void {
  for (let i = 0; i < tabs.length; i++) {
    const tab = tabs[i]
    const view = tab.view
    if (!view || view.id != id) continue
    const name = app.BrowserView.eventName(id)
    if (name == "did-navigate" || name == "did-commit-navigation") {
      const url = app.BrowserView.eventDetail(id)
      if (url.length <= 2048 && (url.startsWith("https://") || url.startsWith("views://"))) {
        if (i == selected) tab.draft = app.value("address")
        if (tab.draft == tab.url) {
          tab.draft = url
          if (i == selected) app.setValue("address", url)
        }
        tab.url = url
      }
      tab.loading = name != "did-navigate"
    } else if (name == "error" || name == "did-fail-navigation") {
      tab.loading = false
      if (i == selected) error("Page unavailable")
    } else return
    updateChrome()
    return
  }
}

export function first(): void { activate(offset) }
export function second(): void { activate(offset + 1) }
export function third(): void { activate(offset + 2) }

export function add(): void {
  if (tabs.length >= 16) { error("Close a tab first"); return }
  tabs.push(new Tab())
  activate(tabs.length - 1)
}

export function closeTab(): void {
  hideMenu()
  const view = tabs[selected].view
  if (view) view.remove()
  tabs.splice(selected, 1)
  if (!tabs.length) tabs.push(new Tab())
  selected = min(selected, tabs.length - 1)
  displayTab()
}

export function toggleMenu(): void {
  menuOpen = !menuOpen
  app.signal("menuClosed", menuOpen ? 0 : 1)
  app.text("menuLabel", menuOpen ? "Done" : "Menu")
  layout()
  if (!menuOpen && tabs[selected].view) tabs[selected].view!.focus()
}
function hideMenu(): void { if (menuOpen) toggleMenu() }

// A blank tab stays entirely local until an address is opened. Once created,
// its sandboxed view owns page history, scroll position and form state.
function navigate(url: string): void {
  hideMenu()
  const tab = tabs[selected]
  const view = tab.view
  if (view) {
    if (!view.loadURL(url)) { error("Check address"); return }
  } else {
    const created = new app.BrowserView(primary.id, url, "pageEvent", "persist:default", false)
    if (!created.id) { updateChrome(); error("Page unavailable"); return }
    tab.view = created
    layout()
    created.setHidden(false)
    created.focus()
  }
  tab.url = url
  tab.draft = url
  tab.loading = true
  app.setValue("address", url)
  error("")
  updateChrome()
}

export function go(): void {
  const raw = app.value("address").trim()
  const explicit = raw.slice(0, 8).toLowerCase() == "https://"
  const url = "https://" + (explicit ? raw.slice(8) : raw)
  const host = hostName(url)
  if (url.length > 2048 || !host.length || host.includes("@") || raw.includes("\\") ||
      raw.includes(" ") || (raw.includes("://") && !explicit)) {
    error("Use HTTPS")
    return
  }
  navigate(url)
}

export function bookmark(): void {
  const url = tabs[selected].url
  if (url) pin = url
  hideMenu()
  updateChrome()
}
export function restore(): void { if (pin.length) navigate(pin) }
export function home(): void { navigate(homePage) }
export function randomArticle(): void { navigate(randomPage) }
export function copyLink(): void {
  const url = tabs[selected].url
  if (url) app.clipboardWriteText(url)
  hideMenu()
}
export function refresh(): void {
  hideMenu()
  const tab = tabs[selected]
  const view = tab.view
  if (!view) return
  if (view.exists()) view.reload()
  else {
    tab.view = null
    navigate(tab.url)
  }
}
export function prev(): void {
  hideMenu()
  const view = tabs[selected].view
  if (view && view.canGoBack()) view.goBack()
}
export function next(): void {
  hideMenu()
  const view = tabs[selected].view
  if (view && view.canGoForward()) view.goForward()
}
