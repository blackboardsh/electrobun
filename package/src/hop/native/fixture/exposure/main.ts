import { window, size, signal, setTimeout } from "electrobun"

// The observer checks the final frame, then requests a normal window close.
export function start(): void {
  window("Spark exposure fixture")
  size(512, 320)
  signal("hot", 0)
  setTimeout("change", 250)
}

export function change(): void {
  signal("hot", 1)
}
