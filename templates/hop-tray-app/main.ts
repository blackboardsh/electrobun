import { window, tray, trayCheckbox, trayItem, signal } from "electrobun"

let focus = false
let count = 0

export function start(): void {
  window("Tray App")
  tray("Show Tray App")
  refresh()
  trayItem("Reset sessions", "reset")
}

function refresh(): void {
  trayCheckbox("Focus mode", "toggle", focus)
  signal("focus", focus ? 1 : 0)
  signal("count", count)
}

export function toggle(): void {
  if (focus) count++
  focus = !focus
  refresh()
}

export function reset(): void {
  count = 0
  focus = false
  refresh()
}
