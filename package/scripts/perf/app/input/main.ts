import { window, size, setTitle, text } from "electrobun"

let count = 0

export function start(): void {
  window("Spark probe 0")
  size(420, 300)
  text("label", "Press")
}

export function press(): void {
  count++
  const message = "Spark probe " + count.toString()
  text("label", message)
  setTitle(message)
}
