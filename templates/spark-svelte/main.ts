import { window, size as windowSize } from "electrobun"

export function start(): void {
  window("Svelte")
  windowSize(900, 700)
}
