// Appended to the actual template by test-spark-kitchen.mjs. Drive only the
// bundled views and wait for the system webview to confirm each navigation.
const left = "views://mainview/left.html"
const right = "views://mainview/right.html"
const detail = "views://mainview/detail.html"
let step = 0
let polls = 0
let firstView!: app.BrowserView
let secondView!: app.BrowserView

let retained = false
let typed = false
export function tabProbe(id: i32): void {
  if (app.BrowserView.eventName(id) == "message") {
    if (id != firstView.id) unreachable()
    const msg = app.BrowserView.eventDetail(id)
    if (msg == "typed") { typed = true; return }
    if (!typed || msg != "first tab") unreachable()
    retained = true
  } else pageEvent(id)
}

export function start(): void {
  openBrowser([left, right])
  if (!app.setInterval("verifyTabs", 60)) unreachable()
}

export function verifyTabs(): void {
  if (++polls > 500) unreachable()
  const tab = tabs[selected]
  const view = tab.view
  // WebView2 can commit history before NavigationCompleted. Wait for each
  // initial page, then verify history and the document itself independently.
  if (!view || !view.exists() || ((step == 0 || step == 2) && tab.loading)) return
  if (step == 0) {
    const bounds = primary.getContentBounds()
    if (!bounds || bounds.width <= 0 || bounds.height <= chromeHeight) unreachable()
    firstView = view
    if (tab.url != left || view.canGoBack()) unreachable()
    navigate(detail)
  } else if (step == 1) {
    if (!view.canGoBack()) return
    if (tab.url != detail || app.value("address") != detail) unreachable()
    if (!typed) {
      if (!view.onEvent("tabProbe") ||
          !view.executeJavascript("if(document.title==='detail'){document.querySelector('input').value='first tab';window.Spark.postMessage('typed')}")) unreachable()
      return
    }
    toggleMenu()
    if (!menuOpen) unreachable()
    bookmark()
    if (menuOpen || pin != detail) unreachable()
    app.setValue("address", "unfinished.example")
    second()
  } else if (step == 2) {
    secondView = view
    if (selected != 1 || view.id == firstView.id || tab.url != right || !firstView.exists() ||
        view.canGoBack() || app.value("address") != right) unreachable()
    restore()
  } else if (step == 3) {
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
