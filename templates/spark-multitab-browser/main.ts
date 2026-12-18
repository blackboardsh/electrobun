import * as app from "electrobun"

// Geometry in logical pixels. Keep in sync with the two rows and menu in style.css.
const chromeHeight = 100
const menuWidth = 228
const menuHeight = 208
const primary = app.BrowserWindow.primary()
const tabs = new Array<Tab>()
let selected = 0
let offset = 0
let menuOpen = false
let homePage = ""
let pin = ""

class Tab {
  view: app.BrowserView | null = null
  draft: string
  loading: bool = false
  constructor(public url: string) { this.draft = url }
}

export function start(): void {
  openBrowser(["https://electrobun.dev/", "https://en.wikipedia.org/", "https://example.com/"])
}

function openBrowser(addresses: string[]): void {
  app.window("Tab Browser")
  app.size(1400, 900)
  homePage = addresses[0]
  pin = homePage
  for (let i = 0; i < addresses.length; i++) tabs.push(new Tab(addresses[i]))
  app.signal("menuClosed", 1)
  app.signal("invalid", 0)
  app.text("notice", "")
  app.text("menuLabel", "Menu")
  updateChrome()
  app.onReady("mounted")
}

export function mounted(): void {
  primary.onEvent("windowEvent")
  activate(0)
}

export function windowEvent(id: i32, event: i32): void {
  if (event == app.WindowEvent.Resize) layout()
}

function layout(): void {
  const view = tabs[selected].view
  const frame = primary.getContentBounds() || primary.getFrame()
  if (!view || !frame) return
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

function label(url: string): string {
  const host = url.slice(8).split("/")[0]
  return host.length > 18 ? host.slice(0, 16) + "…" : host
}

function updateChrome(): void {
  offset = max(0, min(tabs.length - 3, selected - 1))
  for (let i = 0; i < 3; i++) {
    const index = offset + i
    const key = i.toString()
    app.signal("hidden" + key, index >= tabs.length ? 1 : 0)
    app.signal("active" + key, index == selected ? 1 : 0)
    app.text("tab" + key, index < tabs.length ? label(tabs[index].url) : "")
  }
  app.text("counter", (selected + 1).toString() + " / " + tabs.length.toString())
  app.text("pinLabel", "Open " + label(pin))
  const tab = tabs[selected]
  const view = tab.view
  app.signal("noBack", view && view.canGoBack() ? 0 : 1)
  app.signal("noForward", view && view.canGoForward() ? 0 : 1)
  app.text("goLabel", tab.loading ? "…" : "Go")
}

function error(message: string): void {
  app.signal("invalid", message.length > 0 ? 1 : 0)
  app.text("notice", message)
}

// Only allocate a native webview the first time a tab becomes active.
// Retain its document, scroll position, form state and navigation history.
function activate(index: i32): void {
  if (index < 0 || index >= tabs.length) return
  hideMenu()
  const old = tabs[selected]
  if (old.view) {
    old.draft = app.value("address")
    if (index != selected) old.view!.setHidden(true)
  }
  selected = index
  const tab = tabs[index]
  app.setValue("address", tab.draft)
  error("")
  if (!tab.view) {
    const view = new app.BrowserView(primary.id, tab.url, "pageEvent", "persist:default", false)
    if (view.id) {
      tab.view = view
      tab.loading = true
    } else error("Page unavailable")
  }
  layout()
  if (tab.view) {
    tab.view!.setHidden(false)
    tab.view!.focus()
  }
  updateChrome()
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
      if (url.startsWith("https://") || url.startsWith("views://")) {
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
  tabs.push(new Tab(homePage))
  activate(tabs.length - 1)
}

export function closeTab(): void {
  hideMenu()
  const view = tabs[selected].view
  if (view) view.remove()
  tabs.splice(selected, 1)
  if (!tabs.length) tabs.push(new Tab(homePage))
  selected = min(selected, tabs.length - 1)
  app.setValue("address", tabs[selected].draft)
  activate(selected)
}

export function toggleMenu(): void {
  menuOpen = !menuOpen
  app.signal("menuClosed", menuOpen ? 0 : 1)
  app.text("menuLabel", menuOpen ? "Done" : "Menu")
  layout()
  if (!menuOpen && tabs[selected].view) tabs[selected].view!.focus()
}
function hideMenu(): void { if (menuOpen) toggleMenu() }

function navigate(url: string): void {
  hideMenu()
  const tab = tabs[selected]
  const view = tab.view
  if (view && !view.loadURL(url)) { error("Check address"); return }
  tab.url = url
  tab.draft = url
  app.setValue("address", url)
  if (!view) { activate(selected); return }
  tab.loading = true
  error("")
  updateChrome()
}

export function go(): void {
  const raw = app.value("address").trim()
  const url = raw.startsWith("https://") ? raw : "https://" + raw
  if (url.length > 2048 || !url.slice(8).split("/")[0].length ||
      raw.includes(" ") || (raw.includes("://") && !raw.startsWith("https://"))) {
    error("Use HTTPS")
    return
  }
  navigate(url)
}

export function bookmark(): void { pin = tabs[selected].url; hideMenu(); updateChrome() }
export function restore(): void { navigate(pin) }
export function home(): void { navigate(homePage) }
export function copyLink(): void { app.clipboardWriteText(tabs[selected].url); hideMenu() }
export function refresh(): void {
  hideMenu()
  const view = tabs[selected].view
  if (view && view.exists()) view.reload()
  else { tabs[selected].view = null; activate(selected) }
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
