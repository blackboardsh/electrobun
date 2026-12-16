const W = 1616,
  H = 640
import { window, size, text, signal } from "electrobun"
import { IndexedGeometry, Texture, RenderPass, pointerX, pointerY } from "electrobun/thunder"

// One retained quad. Keep geometry fixed and update the RGBA pixels.
const positions = new Float32Array(4 * 11)
const indices = new Uint32Array(6)
const quad = new IndexedGeometry(positions, indices)
const mvp = new Float32Array(16)
const pass = new RenderPass()
const pixels = new Uint8Array(W * H * 4)
const texture = new Texture(W, H, pixels)

function setupQuad(): void {
  for (let i = 0; i < 4; i++) {
    const p = i * 11
    const u = f32(i % 2),
      v = f32(i / 2)
    positions[p] = 2 * u - 1
    positions[p + 1] = 1 - 2 * v
    positions[p + 2] = 0.5
    positions[p + 3] = positions[p + 4] = positions[p + 5] = positions[p + 8] = 1
    positions[p + 9] = u
    positions[p + 10] = v
    mvp[i * 5] = 1
  }
  indices[0] = 0
  indices[1] = 2
  indices[2] = 1
  indices[3] = 1
  indices[4] = 2
  indices[5] = 3
}

const words = Uint32Array.wrap(pixels.buffer)

function present(changed: bool): void {
  if (changed) texture.dispose()
  pass.draw(quad, mvp, 0xffffffff, true, null, null, texture)
  pass.present()
}

// Two isolated 320px pads share a single GPU surface.
const bg: u32 = 0xff1a120f
const ink: u32 = 0xffeee8e6
const sums = new Float32Array(10 * 1024)
const input = new Float32Array(1024)
const counts = new Int32Array(10)
let label = -1,
  pad = -1,
  lastX = 0,
  lastY = 0
let held = false,
  dirty = true

export function start(): void {
  window("Neural Classifier")
  size(1040, 780)
  setupQuad()
  signal("unselected", 1)
  clear()
  // Seed the same seven-segment digit templates as the desktop example.
  const masks: i32[] = [119, 36, 93, 109, 46, 107, 123, 37, 127, 111]
  for (let d = 0; d < 10; d++) {
    for (let y = 5; y <= 26; y++)
      for (let x = 5; x <= 26; x++) {
        const segment =
          y == 5
            ? 0
            : y == 16
              ? 3
              : y == 26
                ? 6
                : x == 5
                  ? y < 16
                    ? 1
                    : 4
                  : x == 26
                    ? y < 16
                      ? 2
                      : 5
                    : -1
        if (segment >= 0 && masks[d] & (1 << segment)) sums[d * 1024 + y * 32 + x] = 1
      }
  }
}

function erase(offset: i32): void {
  for (let j = 0; j < H; j++) words.fill(bg, j * W + offset * 2, j * W + offset * 2 + 640)
  dirty = true
}
export function clear(): void {
  words.fill(0xff120d0b)
  erase(0)
  clearTest()
  for (let y = 0; y < 256; y++) words.fill(bg, y * W + 1360, y * W + 1616)
  for (let i = 0; i < 10; i++) text("score" + i.toString(), "")
  text("status", "Idle")
}
export function clearTest(): void {
  erase(340)
  text("guess", "–")
}
function select(n: i32): void {
  label = n
  for (let i = 0; i < 10; i++) signal("chosen" + i.toString(), i == label ? 1 : 0)
  signal("unselected", 0)
  text("status", "Training digit " + n.toString())
}
export function digit0(): void {
  select(0)
}
export function digit1(): void {
  select(1)
}
export function digit2(): void {
  select(2)
}
export function digit3(): void {
  select(3)
}
export function digit4(): void {
  select(4)
}
export function digit5(): void {
  select(5)
}
export function digit6(): void {
  select(6)
}
export function digit7(): void {
  select(7)
}
export function digit8(): void {
  select(8)
}
export function digit9(): void {
  select(9)
}

// Normalize both pads identically to the original webview. A 2x backing
// texture keeps brush edges smooth. Only the preview shows the 32px grid.
const raw = new Float32Array(1024)
const centered = new Float32Array(1024)
function sample(offset: i32): f32 {
  raw.fill(0)
  centered.fill(0)
  input.fill(0)
  let left = 32,
    top = 32,
    right = -1,
    bottom = -1
  for (let y = 0; y < 640; y++) {
    const start = y * W + offset * 2
    for (let x = 0; x < 640; x++) {
      const pixel = unchecked(words[start + x])
      if (pixel != bg) unchecked((raw[(y / 20) * 32 + x / 20] += f32((pixel & 255) - 15) / 215 / 400))
    }
  }
  for (let i = 0; i < 1024; i++) {
    raw[i] = Mathf.min(1, raw[i] * 1.2)
    if (raw[i] <= 0.08) continue
    left = min(left, i % 32)
    right = max(right, i % 32)
    top = min(top, i / 32)
    bottom = max(bottom, i / 32)
  }
  if (right < left) return 0
  const scale = f32(24) / f32(max(right - left + 1, bottom - top + 1))
  const cx = f32(left + right + 1) * 0.5,
    cy = f32(top + bottom + 1) * 0.5
  for (let i = 0; i < 1024; i++) {
    if (!raw[i]) continue
    const x = i32(Mathf.round((f32(i % 32) - cx) * scale + 16))
    const y = i32(Mathf.round((f32(i / 32) - cy) * scale + 16))
    if (x >= 0 && y >= 0 && x < 32 && y < 32)
      centered[y * 32 + x] = Mathf.max(centered[y * 32 + x], raw[i])
  }
  let norm: f32 = 0
  const a = centered
  for (let y = 1; y < 31; y++)
    for (let x = 1; x < 31; x++) {
      const i = y * 32 + x
      const gx = a[i - 31] + a[i + 1] * 2 + a[i + 33] - a[i - 33] - a[i - 1] * 2 - a[i + 31]
      const gy = a[i + 31] + a[i + 32] * 2 + a[i + 33] - a[i - 33] - a[i - 32] * 2 - a[i - 31]
      input[i] = Mathf.max(a[i], Mathf.min(1, Mathf.sqrt(gx * gx + gy * gy)))
      norm += input[i] * input[i]
    }
  for (let i = 0; i < 1024; i++) {
    const color: u32 = 0xff000000 | (u32(input[i] * 255) * 0x10101)
    const p = (i / 32) * 8 * W + 1360 + (i % 32) * 8
    for (let y = 0; y < 8; y++) words.fill(color, p + y * W, p + y * W + 8)
  }
  dirty = true
  return Mathf.sqrt(norm)
}
function classify(): void {
  const energy = sample(340)
  if (!energy) return
  let best: f32 = -1,
    digit = 0
  for (let d = 0; d < 10; d++) {
    let sum: f32 = 0,
      norm: f32 = 0
    for (let i = 0; i < 1024; i++) {
      const v = sums[d * 1024 + i]
      sum += input[i] * v
      norm += v * v
    }
    const score = sum / (energy * Mathf.sqrt(norm))
    const digits = (1000 + i32(Mathf.round(score * 1000))).toString()
    text(
      "score" + d.toString(),
      d.toString() + "    " + (digits == "2000" ? "1.000" : "0." + digits.slice(1)),
    )
    if (score > best) {
      best = score
      digit = d
    }
  }
  text("guess", digit.toString())
  text("status", "Inference complete")
}
export function save(): void {
  if (label < 0) {
    text("status", "Choose a digit")
    return
  }
  if (!sample(0)) {
    text("status", "Draw a sample first")
    return
  }
  for (let i = 0; i < 1024; i++) sums[label * 1024 + i] += input[i]
  counts[label]++
  clear()
  text("status", "Saved " + label.toString() + " · " + counts[label].toString() + " samples")
}
// Rasterize the swept 18-point brush with a one-pixel coverage fringe.
function stamp(x: i32, y: i32): void {
  for (let j = max(0, y - 18); j <= min(639, y + 18); j++) {
    for (let i = max(0, x - 18); i <= min(639, x + 18); i++) {
      const d = (i - x) * (i - x) + (j - y) * (j - y)
      if (d > 342) continue
      const p = j * W + pad * 2 + i
      if (d < 306) {
        words[p] = ink
        continue
      }
      const a = f32(18.5) - Mathf.sqrt(f32(d))
      const c = u32(a * 215)
      if (c + 15 > (words[p] & 255)) words[p] = bg + c * 0x10101
    }
  }
  dirty = true
}
export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  const px = i32((pointerX() + 1) * 808),
    y = i32((f32(1) - pointerY()) * 320)
  if (pressed && !held) {
    pad = px >= 0 && px < 640 ? 0 : px >= 680 && px < 1320 ? 340 : -1
    lastX = px - pad * 2
    lastY = y
  }
  const x = px - pad * 2
  if (pressed && pad >= 0 && x >= 0 && x < 640 && y >= 0 && y < 640) {
    const steps = max(1, max(abs(x - lastX), abs(y - lastY)) / 3)
    if (!held || x != lastX || y != lastY)
      for (let i = 0; i <= steps; i++)
        stamp(lastX + ((x - lastX) * i) / steps, lastY + ((y - lastY) * i) / steps)
    lastX = x
    lastY = y
  }
  if (held && !pressed) {
    if (pad == 340) classify()
    if (pad == 0) sample(0)
  }
  held = pressed != 0
  present(dirty)
  dirty = false
}
