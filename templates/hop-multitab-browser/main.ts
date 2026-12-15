import { window, size as windowSize, signal, text, navigate, reload, back, forward, value, setValue } from "electrobun"

const homePage = "https://example.com/"
const tabs: string[] = [homePage, "https://electrobun.dev/", "https://en.wikipedia.org/"]
let current = 0
let startIndex = 0
let pinned = homePage

export function start(): void {
  window("Tab Browser")
  windowSize(1400, 900)
  updateTabs()
}

// Keep three tab buttons visible even when many pages are open.
function updateTabs(): void {
  startIndex = max(0, min(tabs.length - 3, current - 1))
  for (let slot = 0; slot < 3; slot++) {
    const index = slot + startIndex
    const key = slot.toString()
    signal("hidden"+key, index >= tabs.length ? 1 : 0)
    signal("active"+key, index == current ? 1 : 0)
    if (index < tabs.length) {
      const host = tabs[index].slice(8).split("/")[0]
      text("tab"+key, host.length > 14 ? host.slice(0,12) + "…" : host)
    }
  }
  text("counter", (current+1).toString() + " of " + tabs.length.toString())
}

function select(index: i32): void {
  if (index < 0 || index >= tabs.length) return
  current = index
  setValue("address", tabs[index])
  navigate(tabs[index])
  updateTabs()
}

export function add(): void {
  tabs.push(homePage)
  select(tabs.length - 1)
}

export function closeTab(): void {
  if (tabs.length == 1) return home()
  tabs.splice(current, 1)
  select(min(current, tabs.length - 1))
}

export function go(): void {
  const url = value("address").trim()
  if (!url.length || url.length > 2048 || url.includes(" ")) return
  if (url.includes("://") && !url.startsWith("https://")) return
  tabs[current] = url.startsWith("https://") ? url : "https://" + url
  select(current)
}

export function home(): void { tabs[current] = homePage; select(current) }
export function bookmark(): void { pinned = tabs[current] }
export function restore(): void { tabs[current] = pinned; select(current) }
export function first(): void { select(startIndex) }
export function second(): void { select(startIndex+1) }
export function third(): void { select(startIndex+2) }
export function refresh(): void { reload() }
export function prev(): void { back() }
export function next(): void { forward() }
