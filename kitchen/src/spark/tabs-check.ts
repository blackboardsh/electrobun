// Appended to the actual template by test-spark-kitchen.mjs. Drive only the
// bundled views and wait for the system webview to confirm each navigation.
const left = "views://mainview/left.html"
const right = "views://mainview/right.html"
const detail = "views://mainview/detail.html"
let step = -1
let polls = 0
let firstView!: app.BrowserView
let secondView!: app.BrowserView

let leftReady = false
let rightReady = false
let detailReady = false
let retained = false
let typed = false
export function tabProbe(id: i32): void {
  if (app.BrowserView.eventName(id) == "message") {
    const msg = app.BrowserView.eventDetail(id)
    if (msg == "left" && id == firstView.id) { leftReady = true; return }
    if (msg == "right" && id == secondView.id) { rightReady = true; return }
    if (msg == "detail" && id == secondView.id) { detailReady = true; return }
    if (id != firstView.id) unreachable()
    if (msg == "typed") { typed = true; return }
    if (!typed || msg != "first tab") unreachable()
    retained = true
  } else pageEvent(id)
}

// A committed URL alone does not prove a usable document. Probe the actual
// input and bridge, independently of WebView2's NavigationCompleted timing.
function probePage(view: app.BrowserView, title: string): void {
  if (!view.onEvent("tabProbe") ||
      !view.executeJavascript("if(document.title==='" + title + "' && document.querySelector('input') && window.Spark) window.Spark.postMessage(document.title)")) unreachable()
}

export function start(): void {
  interactiveStart()
  if (!app.setInterval("verifyTabs", 60)) unreachable()
}

export function verifyTabs(): void {
  if (++polls > 500) unreachable()
  const tab = tabs[selected]
  const view = tab.view
  if (step == -1) {
    // New tabs render locally until the first navigation creates a view.
    if (selected != 0 || tabs.length != 1 || view != null || tab.url.length != 0) unreachable()
    const bounds = primary.getContentBounds()
    if (!bounds || bounds.width <= 0 || bounds.height <= chromeHeight) return
    navigate(left)
    step = 0
    return
  }
  if (!view || !view.exists()) return
  if (step == 0) {
    const bounds = primary.getContentBounds()
    if (!bounds || bounds.width <= 0 || bounds.height <= chromeHeight) unreachable()
    firstView = view
    if (!leftReady) { probePage(view, "left"); return }
    if (tab.url != left || view.canGoBack()) unreachable()
    navigate(detail)
  } else if (step == 1) {
    if (!view.canGoBack()) return
    if (tab.url != detail || app.value("address") != detail) unreachable()
    if (!typed) {
      if (!view.executeJavascript("if(document.title==='detail'){document.querySelector('input').value='first tab';window.Spark.postMessage('typed')}")) unreachable()
      return
    }
    toggleMenu()
    if (!menuOpen) unreachable()
    bookmark()
    if (menuOpen || pin != detail) unreachable()
    app.setValue("address", "unfinished.example")
    add()
    if (selected != 1 || tabs.length != 2 || tabs[1].view != null || tabs[1].url.length != 0) unreachable()
    navigate(right)
  } else if (step == 2) {
    secondView = view
    if (!rightReady) { probePage(view, "right"); return }
    if (selected != 1 || view.id == firstView.id || tab.url != right || !firstView.exists() ||
        view.canGoBack() || app.value("address") != right) unreachable()
    restore()
  } else if (step == 3) {
    // restore() updates tab.url immediately. Do not hide this tab until
    // the second document and its own message bridge have answered.
    if (!detailReady) { probePage(view, "detail"); return }
    if (!view.canGoBack()) return
    if (tab.url != detail) unreachable()
    first()
    if (app.value("address") != "unfinished.example") unreachable()
    if (!firstView.executeJavascript("window.Spark.postMessage(document.querySelector('input').value)")) unreachable()
  } else if (step == 4) {
    if (!retained) return
    app.setValue("address", detail)
    prev()
  } else if (step == 5) {
    if (tab.url != left || !view.canGoForward()) return
    if (view.id != firstView.id || !secondView.canGoBack() || tabs[1].url != detail) unreachable()
    next()
  } else if (step == 6) {
    if (tab.url != detail || !view.canGoBack()) return
    second()
    prev()
  } else if (step == 7) {
    if (tab.url != right || !view.canGoForward()) return
    if (view.id != secondView.id || firstView.canGoForward()) unreachable()
    toggleMenu()
    closeTab()
  } else {
    if (secondView.exists()) return
    if (secondView.focus()) unreachable()
    if (selected || tabs.length != 1 || menuOpen || view.id != firstView.id ||
        app.value("address") != detail || !view.canGoBack()) unreachable()
    app.quit()
  }
  step++
}
