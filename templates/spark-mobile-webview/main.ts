import { window, signal, text } from "electrobun"

let duration: i32 = 180
let left: i32 = duration
let running = false

function update(): void {
  signal("left", left)
  signal("duration", duration)
  text("toggle", running ? "Pause" : left == 0 ? "Brew again" : "Start brewing")
  signal("running", running ? 1 : 0)
}

export function start(): void { window("Tea Timer"); update() }
export function selectTea(seconds: i32): void {
  if (seconds < 1 || seconds > 900) return
  left = duration = seconds
  running = false
  update()
}
export function reset(): void { selectTea(duration) }
export function toggle(): void {
  if (left == 0) left = duration
  running = !running
  update()
}
export function elapsed(seconds: i32): void {
  if (!running || seconds <= 0) return
  left = max(0, left - seconds)
  if (left == 0) running = false
  update()
}
