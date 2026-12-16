import { window, size, signal, text, value } from "electrobun"
import { Frame, pointerX, pointerY, surfaceWidth, surfaceHeight } from "electrobun/thunder"

// Same logical units, 44px spatial hash and fixed step as rust-flock-wgpu.
const batch = new Frame()
const limit = 5000
const x = new Float32Array(limit),
  y = new Float32Array(limit)
const u = new Float32Array(limit),
  v = new Float32Array(limit)
const tone = new Float32Array(limit)
const du = new Float32Array(limit),
  dv = new Float32Array(limit)
const grid = new Int32Array(160 * 120),
  next = new Int32Array(limit)
let n = 0,
  agents = 2600,
  seed: u32 = 1327
let speed: f32 = 145,
  repel: f32 = 6.5,
  cohesion: f32 = 3.25,
  separation: f32 = 5.5
let w: f32 = 860,
  h: f32 = 664,
  mx: f32 = 0,
  my: f32 = 0
let elapsed: f32 = 0,
  frames = 0

function random(): f32 {
  seed ^= seed << 13
  seed ^= seed >> 17
  seed ^= seed << 5
  return f32(seed >> 8) / 16777216
}
export function start(): void {
  window("Flocking")
  size(1120, 740)
  signal("count", agents)
}
function setting(name: string, fallback: f32, low: f32, high: f32): f32 {
  const s = value(name)
  return s.length ? Mathf.max(low, Mathf.min(high, F32.parseFloat(s))) : fallback
}
export function tune(): void {
  agents = i32(setting("agents", f32(agents), 400, 5000))
  repel = setting("repel", repel * 4, 0, 40) * 0.25
  speed = setting("speed", speed, 40, 260)
  cohesion = setting("cohesion", cohesion * 4, 0, 40) * 0.25
  separation = setting("separation", separation * 4, 0, 40) * 0.25
  signal("count", agents)
}
let columns = 0,
  rows = 0
function col(px: f32): i32 {
  return max(0, min(columns - 1, i32(px / 44)))
}
function row(py: f32): i32 {
  return max(0, min(rows - 1, i32(py / 44)))
}
function wrap(p: f32, span: f32): f32 {
  return p < -8 ? p + span + 16 : p > span + 8 ? p - span - 16 : p
}
function prepare(): void {
  const width = surfaceWidth(),
    height = surfaceHeight()
  if (width > 0 && height > 0) {
    w = width
    h = height
  }
  mx = (pointerX() + 1) * w * 0.5
  my = (f32(1) - pointerY()) * h * 0.5
  n = min(agents, n)
  while (n < agents) {
    const theta = random() * Mathf.PI * 2,
      s = f32(80) + random() * 80
    x[n] = random() * w
    y[n] = random() * h
    u[n] = Mathf.cos(theta) * s
    v[n] = Mathf.sin(theta) * s
    tone[n++] = random()
  }
  columns = min(160, i32(Mathf.ceil(w / 44)))
  rows = min(120, i32(Mathf.ceil(h / 44)))
  grid.fill(-1, 0, columns * rows)
  for (let i = 0; i < n; i++) {
    const cell = row(y[i]) * columns + col(x[i])
    next[i] = grid[cell]
    grid[cell] = i
  }
}

// Process a bounded number of neighbours per submission on interpreted hosts.
// Positions stay fixed until every bird has sampled the same simulation state.
let cursor = 0
function step(): void {
  if (!cursor) prepare()
  let budget = 320000
  const radius = f32(76) + repel * 18
  while (cursor < n && budget > 0) {
    const i = cursor++
    const px = x[i],
      py = y[i],
      cx = col(px),
      cy = row(py)
    let ax: f32 = 0,
      ay: f32 = 0,
      sx: f32 = 0,
      sy: f32 = 0,
      vx: f32 = 0,
      vy: f32 = 0,
      count: f32 = 0
    for (let r = max(0, cy - 1); r <= min(cy + 1, rows - 1); r++) {
      for (let c = max(0, cx - 1); c <= min(cx + 1, columns - 1); c++) {
        for (let j = grid[r * columns + c]; j >= 0; j = unchecked(next[j])) {
          budget--
          const a = unchecked(x[j]) - px,
            b = unchecked(y[j]) - py
          const d = a * a + b * b
          if (d <= 0.001 || d >= 56 * 56) continue
          count++
          ax += a
          ay += b
          vx += unchecked(u[j])
          vy += unchecked(v[j])
          if (d < 22 * 22) {
            const inv = f32(1) / Mathf.max(4, d)
            sx -= a * inv
            sy -= b * inv
          }
        }
      }
    }
    if (count > 0) {
      ax = (vx / count - u[i]) * 0.55 + (ax / count) * 0.018 * cohesion + sx * 1650 * separation
      ay = (vy / count - v[i]) * 0.55 + (ay / count) * 0.018 * cohesion + sy * 1650 * separation
    }
    const dx = px - mx,
      dy = py - my,
      d2 = dx * dx + dy * dy
    if (d2 > 0.001 && d2 < radius * radius) {
      const d = Mathf.sqrt(d2),
        falloff = f32(1) - d / radius
      const force = falloff * falloff * (f32(900) + repel * 260)
      ax += (dx / d) * force
      ay += (dy / d) * force
    }
    vx = u[i] + ax / 60
    vy = v[i] + ay / 60
    const s = Mathf.max(0.001, Mathf.sqrt(vx * vx + vy * vy))
    const scale = Mathf.min(speed * 1.85, Mathf.max(speed * 0.35, s)) / s
    du[i] = vx * scale
    dv[i] = vy * scale
  }
  if (cursor < n) return
  cursor = 0
  for (let i = 0; i < n; i++) {
    u[i] = du[i]
    v[i] = dv[i]
    x[i] = wrap(x[i] + u[i] / 60, w)
    y[i] = wrap(y[i] + v[i] / 60, h)
  }
}
function rgb(r: f32, g: f32, b: f32): u32 {
  return (u32(Mathf.min(1, r) * 255) << 16) | (u32(g * 255) << 8) | u32(b * 255)
}
function vertex(px: f32, py: f32, color: u32): void {
  batch.vertex((px * 2) / w - 1, f32(1) - (py * 2) / h, 0.5, 1, color)
}
export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  step()
  elapsed += dt
  frames++
  if (elapsed >= 0.25) {
    signal("fps", Mathf.round(f32(frames) / elapsed))
    text("surface", i32(w).toString() + " × " + i32(h).toString())
    text("cursor", i32(mx).toString() + ", " + i32(my).toString())
    elapsed = 0
    frames = 0
  }
  for (let i = 0; i < n; i++) {
    const px = x[i],
      py = y[i],
      a = px - mx,
      b = py - my
    const influence = Mathf.max(0, f32(1) - Mathf.sqrt(a * a + b * b) / 170)
    const s = Mathf.max(0.001, Mathf.sqrt(u[i] * u[i] + v[i] * v[i]))
    const length = (f32(3.3) + (s / speed) * 2.4) / s
    const tx = u[i] * length,
      ty = v[i] * length
    const red: f32 = 0.2 + influence * 0.78 + tone[i] * 0.08
    const green: f32 = 0.62 + tone[i] * 0.3
    const blue: f32 = 0.76 + (f32(1) - influence) * 0.18
    const tail = rgb(0.08 + red * 0.45, green * 0.82, blue)
    vertex(px + tx * 2.2, py + ty * 2.2, rgb(red, green, blue))
    vertex(px - tx - ty * 0.9, py - ty + tx * 0.9, tail)
    vertex(px - tx + ty * 0.9, py - ty - tx * 0.9, tail)
  }
  batch.present()
}
