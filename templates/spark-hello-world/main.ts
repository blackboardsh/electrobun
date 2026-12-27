import { setup } from "./cube"
export { frame } from "./cube"
import { window, size as windowSize, tray, trayItem, trayCheckbox, signal, text } from "electrobun"

let count: i32 = 0
let dark = false

export function start(): void {
  window("Hello Spark")
  windowSize(800, 800)
  setup()
  tray("Show Hello Spark")
  updateTheme()
  trayItem("Reset Counter", "reset")
  signal("count", count)
}

function updateTheme(): void {
  trayCheckbox("Dark Mode", "toggleDark", dark)
  signal("dark", dark ? 1 : 0)
  text("theme", dark ? "Light mode" : "Dark mode")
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
