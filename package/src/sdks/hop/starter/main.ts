import { window, tray, signal } from "hop"

let count: i32 = 0

export function start(): void {
  window("Hello Hop")
  tray("Show Hello Hop")
  signal("count", count)
}

export function bump(): void {
  count += 1
  signal("count", count)
}
