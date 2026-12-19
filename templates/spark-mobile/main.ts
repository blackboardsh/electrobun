import { window, signal } from "electrobun"

let count: i32 = 0

export function start(): void {
  window("Spark Mobile")
  signal("count", count)
}

export function bump(): void {
  count += 1
  signal("count", count)
}

export function reset(): void {
  count = 0
  signal("count", count)
}
