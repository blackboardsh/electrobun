import { setup } from "./cube"
export { frame } from "./cube"
import { window, tray, trayItem, trayCheckbox, signal } from "electrobun"

let count: i32 = 0
let dark = false

export function start(): void {
  window("Hello Hop")
  setup()
  tray("Show Hello Hop")
  updateTheme()
  trayItem("Reset Counter", "reset")
  signal("count", count)
}

function updateTheme(): void {
  trayCheckbox("Dark Mode", "toggleDark", dark)
  signal("dark", dark ? 1 : 0)
}

export function toggleDark(): void {
  dark = !dark
  updateTheme()
}

export function bump(): void {
  count += 1
  signal("count", count)
}

export function reset(): void {
  count = 0
  signal("count", count)
}
