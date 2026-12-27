import {
  window, size, transparent, alwaysOnTop, pointerPassthrough, move,
  getCursorScreenPoint, getAllDisplays, Display, tray, trayItem, trayCheckbox,
} from "electrobun"
import { prefersReducedMotion } from "electrobun/thunder"
import { paint, pose } from "./artwork"

const coats: u32[] = [0xffffff, 0xffc58d, 0xd7c2ff, 0xffbfd6]
const names = ["Snow", "Honey", "Lilac", "Rose"]
const scales: f32[] = [0.56, 0.78, 1]
const sizes = ["Small", "Medium", "Large"]
let coat = 0, zoom = 1
let paused = false, dirty = true

export function start(): void {
  window("Cursor Bunny")
  size(144, 144)
  transparent(true)
  alwaysOnTop(true)
  pointerPassthrough(true)
  tray("Show Cursor Bunny")
  menu()
  paint()
}

function menu(): void {
  trayCheckbox("Pause following", "togglePause", paused)
  trayItem("Color · " + names[coat], "nextColor")
  trayItem("Size · " + sizes[zoom], "nextSize")
  // The desktop adds Quit Cursor Bunny.
  dirty = true
}

export function togglePause(): void {
  paused = !paused
  tracking = false
  idle = joy = 0
  reversals = 0
  menu()
}

export function nextColor(): void {
  coat = (coat + 1) % coats.length
  menu()
}

export function nextSize(): void {
  zoom = (zoom + 1) % scales.length
  menu()
}

// Count only deliberate reversals. Slow motion and small tremors are ignored.
let markX: f32 = 0, markY: f32 = 0, lastX: f32 = 0, lastY: f32 = 0
let reversals = 0
let shakeTime: f32 = 0, shakeSpan: f32 = 0, joy: f32 = 0

function shake(x: f32, y: f32): void {
  const dx = x - markX, dy = y - markY
  const length = Mathf.sqrt(dx * dx + dy * dy)
  if (length < 18 || joy > 0) return
  if (shakeTime <= 0 || shakeSpan <= 0) reversals = 0
  if (shakeTime > 0 && dx * lastX + dy * lastY < -0.65 * length) {
    if (reversals == 0) shakeSpan = 0.48
    reversals++
  }
  if (reversals >= 3) {
    joy = 1
    reversals = 0
  }
  markX = x
  markY = y
  lastX = dx / length
  lastY = dy / length
  shakeTime = 0.19
}

let displays: Display[] = []
let refresh: f32 = 0
let screen: i64 = 0
let side: f32 = 1
let tracking = false
let x: f32 = 0, y: f32 = 0, px: f32 = 0, py: f32 = 0
let windowX = i32.MIN_VALUE, windowY = i32.MIN_VALUE
let time: f32 = 0, elapsed: f32 = 0, idle: f32 = 0
let gait: f32 = 0, speed: f32 = 0, face: f32 = -1, look: f32 = 0, nap: f32 = 0

function clamp(n: f32, lo: f32, hi: f32): f32 {
  return Mathf.max(lo, Mathf.min(hi, n))
}

function follow(dt: f32, still: bool): void {
  const point = getCursorScreenPoint()
  if (!point) {
    tracking = false
    speed = 0
    return
  }
  const mx = f32(point.x), my = f32(point.y)
  if (!tracking || mx != px || my != py) idle = 0
  if (!tracking) {
    markX = mx
    markY = my
    shakeTime = 0
  } else shake(mx, my)
  px = mx
  py = my

  // Keep the rabbit on the pointer's display, including screens left of origin.
  if (!tracking || refresh <= 0) {
    displays = getAllDisplays()
    refresh = 1
  }
  const gap: f32 = 22 + 40 * scales[zoom]
  let tx = mx + side * gap - 72, ty = my - 52
  for (let i = 0; i < displays.length; i++) {
    const bounds = displays[i].bounds
    if (mx < bounds.x || mx >= bounds.x + bounds.width ||
        my < bounds.y || my >= bounds.y + bounds.height) continue
    if (screen != displays[i].id) tracking = false
    screen = displays[i].id
    const area = displays[i].workArea
    const right = f32(area.x + area.width)
    if (mx + gap + 72 > right) side = -1
    else if (mx + gap + 104 < right || mx - gap - 72 < f32(area.x)) side = 1
    tx = clamp(mx + side * gap - 72, f32(area.x), right - 144)
    ty = clamp(ty, f32(area.y), f32(area.y + area.height) - 144)
    break
  }

  const dx = tx - x, dy = ty - y
  const distance = Mathf.sqrt(dx * dx + dy * dy)
  const rate: f32 = 9 + Mathf.min(8, distance / 120)
  const catchUp: f32 = !tracking || still || distance < 0.2 ? 1 : 1 - Mathf.exp(-rate * dt)
  x += dx * catchUp
  y += dy * catchUp
  const left = i32(Mathf.round(x)), top = i32(Mathf.round(y))
  if (left != windowX || top != windowY) {
    move(left, top)
    windowX = left
    windowY = top
  }
  const ease: f32 = still ? 1 : 1 - Mathf.exp(-14 * dt)
  speed += ((tracking && !still ? Mathf.min(1, distance / 62) : 0) - speed) * ease
  // Look into the dash, then turn back toward the resting pointer.
  const gaze = clamp((mx - x - 72) / 44, -1, 1)
  const heading = clamp(dx / 44, -1, 1)
  face += (gaze + (heading - gaze) * speed - face) * ease
  look += (clamp((my - y - 72) / 50, -1, 1) - look) * ease
  tracking = true
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, down: i32): void {
  if (paused) {
    if (dirty || isDefined(SPARK_NATIVE)) pose(0, 0, 0, face, 0, 1, 0, scales[zoom], coats[coat], true)
    dirty = false
    return
  }
  // Poll less often during a nap. A paused bunny never samples the pointer.
  elapsed += dt
  const still = prefersReducedMotion()
  if (dirty || elapsed >= (idle > 6 ? 0.10 : idle > 1 ? 0.032 : 0.012)) {
    const step = elapsed
    elapsed = 0
    time = (time + step) % 3600
    idle += step
    refresh -= step
    shakeTime -= step
    shakeSpan -= step
    joy = Mathf.max(0, joy - step / 1.2)
    follow(step, still)
    gait = (gait + step * (15 + 9 * speed)) % (2 * Mathf.PI)
    const sleep: f32 = idle > 5 ? 1 : 0
    nap += (sleep - nap) * (still ? 1 : Mathf.min(1, step * (idle > 5 ? 4 : 14)))
  } else if (!isDefined(SPARK_NATIVE)) return
  // A native drawable needs a fresh submission even between simulation steps.
  pose(time, gait, speed, face, look, nap, joy, scales[zoom], coats[coat], still)
  dirty = false
}
