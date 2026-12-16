// Sun gate, a Hop / Thunder port of Lovis Odin's Cloud Lab.
// https://github.com/lovisdotio/cloud-lab/blob/ca81df11147cdfc32b9a65cac83fc8c7dc6e5ba3/examples/index.html
// See artwork.ts for the original GLSL, cumulus seed data and MIT license.
import { window, size, text } from "electrobun"
import { Pass, pixelWidth, pixelHeight, prefersReducedMotion } from "electrobun/thunder"
import { volume, bake, trace, finish, lobes } from "./artwork"

// Reproduce engine/noise.mjs locally. Only the seven small lattices are
// random. The seamless 96³ RGBA8 volume is identical across runs.
let seed: u32 = 773134
function lattice(n: i32, channels: i32): Float32Array {
  const a = new Float32Array(n * n * n * channels)
  for (let i = 0; i < a.length; i++) {
    seed = 1664525 * seed + 1013904223
    unchecked((a[i] = f32(f64(seed) / 4294967296)))
  }
  return a
}
const f4 = lattice(4, 1),
  f8 = lattice(8, 1),
  f16 = lattice(16, 1),
  f32s = lattice(32, 1)
const w5 = lattice(5, 3),
  w11 = lattice(11, 3),
  w23 = lattice(23, 3)
function smooth(t: f64): f64 {
  return t * t * (3 - 2 * t)
}
function lerp(a: f64, b: f64, t: f64): f64 {
  return a + t * (b - a)
}
function field(a: Float32Array, n: i32, x: f64, y: f64, z: f64): f64 {
  x *= n
  y *= n
  z *= n
  const i = i32(x),
    j = i32(y),
    k = i32(z),
    m = (i + 1) % n
  const u = smooth(x - i),
    v = smooth(y - j),
    w = smooth(z - k)
  const p = (k * n + j) * n,
    q = (k * n + ((j + 1) % n)) * n,
    r = (((k + 1) % n) * n + j) * n,
    s = (((k + 1) % n) * n + ((j + 1) % n)) * n
  return lerp(
    lerp(lerp(a[p + i], a[p + m], u), lerp(a[q + i], a[q + m], u), v),
    lerp(lerp(a[r + i], a[r + m], u), lerp(a[s + i], a[s + m], u), v),
    w,
  )
}
function cell(a: Float32Array, n: i32, x: f64, y: f64, z: f64): f64 {
  x *= n
  y *= n
  z *= n
  const i = i32(x),
    j = i32(y),
    k = i32(z)
  let r: f64 = 1
  for (let c = k - 1; c <= k + 1; c++)
    for (let b = j - 1; b <= j + 1; b++) {
      const row = (((c + n) % n) * n + ((b + n) % n)) * n
      for (let d = i - 1; d <= i + 1; d++) {
        const q = 3 * (row + ((d + n) % n))
        const px = d - x + unchecked(a[q]),
          py = b - y + unchecked(a[q + 1]),
          pz = c - z + unchecked(a[q + 2])
        r = Math.min(r, px * px + py * py + pz * pz)
      }
    }
  return 1 - Math.sqrt(r)
}
const cells = new Uint8ClampedArray(96 * 96 * 96 * 4)
function noise(first: i32, end: i32): void {
  let p = first * 96 * 96 * 4
  for (let z = first; z < end; z++)
    for (let y = 0; y < 96; y++)
      for (let x = 0; x < 96; x++) {
        const q = (x + 0.5) / 96,
          r = (y + 0.5) / 96,
          s = (z + 0.5) / 96
        cells[p++] = i32(
          nearest(
            (0.58 * field(f4, 4, q, r, s) +
              0.25 * field(f8, 8, q, r, s) +
              0.12 * field(f16, 16, q, r, s) +
              0.05 * field(f32s, 32, q, r, s)) *
              255,
          ),
        )
        cells[p++] = i32(nearest(cell(w5, 5, q, r, s) * 255))
        cells[p++] = i32(nearest(cell(w11, 11, q, r, s) * 255))
        cells[p++] = i32(nearest(cell(w23, 23, q, r, s) * 255))
      }
}

// Scaffold the same signed distance field as engine/forms.mjs.
function scaffold(): Uint8Array {
  const data = new Uint8Array(112 * 80 * 112)
  const sx = 112 / 11.6,
    sy = 80 / 7.5,
    gain = 127.5 / 0.84
  for (let p = 0; p < lobes.length; p += 7) {
    const cx = lobes[p] * sx + 55.5,
      cy = (lobes[p + 1] - 2) * sy + 39.5,
      cz = lobes[p + 2] * sx + 55.5
    const rx = lobes[p + 3],
      ry = lobes[p + 4],
      rz = lobes[p + 5],
      width = lobes[p + 6] * gain
    const ax = rx * sx,
      ay = ry * sy,
      az = rz * sx,
      r = Math.min(rx, Math.min(ry, rz)),
      rel = 1 + Math.min(0.86, 0.49 / r)
    const x0 = max(0, i32(Math.floor(cx - ax * rel))),
      x1 = min(112, i32(Math.ceil(cx + ax * rel)) + 1)
    const y0 = max(0, i32(Math.floor(cy - ay * rel))),
      y1 = min(80, i32(Math.ceil(cy + ay * rel)) + 1)
    const z0 = max(0, i32(Math.floor(cz - az * rel))),
      z1 = min(112, i32(Math.ceil(cz + az * rel)) + 1)
    for (let z = z0; z < z1; z++)
      for (let y = y0; y < y1; y++) {
        const dy = (y - cy) / ay,
          dz = (z - cz) / az,
          d = dy * dy + dz * dz
        if (d > rel * rel) continue
        for (let x = x0; x < x1; x++) {
          const dx = (x - cx) / ax,
            dist = d + dx * dx
          if (dist > rel * rel) continue
          const i = (z * 80 + y) * 112 + x,
            v = 127.5 + gain * r * (1 - Math.sqrt(dist))
          const b = f64(data[i]),
            t = Math.max(0, width - Math.abs(b - v))
          data[i] = u8(Math.min(255, Math.max(v, b) + (0.25 * t * t) / width + 0.5))
        }
      }
  }
  return data
}

// Camera.flight for the 54-second cumulus loop in examples/camera.mjs.
const keys: f64[] = [
  0.17,
  0,
  0,
  0,
  0.035,
  40.5,
  -0.25,
  1.52,
  -5.76,
  0.14,
  0.035 * 0.63,
  48,
  -0.11,
  2.45,
  -3.45,
  0.38,
  0.08 * 0.22,
  56,
  0.36,
  1.97,
  -1.26,
  0.53,
  0.08,
  65,
  0.75,
  2.25,
  0.34,
  -0.48,
  0.155,
  66,
  2.22,
  2.61,
  1.67,
  -2.04,
  -0.095,
  61,
  3.71,
  3.04,
  4.7,
  -2.47,
  -0.16,
  54,
  0.98,
  3.74,
  7.3,
  -3.01,
  -0.29,
  49,
  -4.63,
  4.78,
  5.84,
  -3.83,
  -0.39,
  51,
  -7.77,
  4.49,
  0.07,
  -4.71,
  -0.31,
  47,
  -6.61,
  3.08,
  -4.85,
  -5.32,
  -0.13,
  45,
  -3.57,
  1.64,
  -8,
  -5.84,
  0.035 * 0.81,
  43,
]
function at(j: i32, l: i32): f64 {
  return keys[((j + 12) % 12) * 6 + l] - (l == 3 ? 2 * Math.PI * Math.floor(f64(j) / 12) : 0)
}
function key(k: f64, l: i32): f64 {
  const i = i32(k),
    t = k - i,
    a = at(i - 1, l),
    b = at(i, l),
    c = at(i + 1, l),
    d = at(i + 2, l)
  return b + 0.5 * t * (c - a + t * (2 * a - 5 * b + 4 * c - d + t * (3 * (b - c) + d - a)))
}
const rad = Math.PI / 180
const sx = Math.sin(56 * rad) * Math.cos(13 * rad),
  sy = Math.sin(13 * rad),
  sz = Math.cos(56 * rad) * Math.cos(13 * rad)
function uniform(name: string, x: f64, y: f64 = 0, z: f64 = 0): void {
  Pass.uniform(name, f32(x), f32(y), f32(z))
}
function prepare(): void {
  const header = "#version 300 es\n"
  Pass.program(0, header + "#define BUILD_FIELD\n" + volume + bake)
  Pass.program(1, header + volume + bake)
  Pass.program(2, header + volume + trace)
  Pass.program(3, header + finish)
  Pass.volume(0, 96, 96, 96, 4, 1, Uint8Array.wrap(cells.buffer))
  Pass.volume(1, 112, 80, 112, 1, 0, scaffold())
  Pass.volume(2, 160, 112, 160, 2)
  Pass.volume(3, 96, 72, 96, 4)
  Pass.target(4)
  Pass.target(5)
  Pass.draw(0, 2)
  Pass.draw(1, 3)
}
let time: f64 = 0,
  playing = true,
  ready = false,
  row = 0,
  changed = false
let oldAspect: f32 = 0,
  oldWidth: f32 = 0,
  oldHeight: f32 = 0
export function start(): void {
  window("Cloud Lab · Sun gate")
  size(980, 600)
  text("label", "Preparing the sky…")
}
export function toggle(): void {
  if (!ready) return
  playing = !playing
  changed = true
  text("label", playing ? "Pause" : "Fly")
}
export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  if (row < 96) {
    noise(row, row + 12)
    row += 12
    if (row < 96) return
  }
  if (!ready) {
    playing = !prefersReducedMotion()
    text("label", playing ? "Pause" : "Fly")
  }
  const w = pixelWidth(),
    h = pixelHeight()
  if (ready && !changed && !playing && aspect == oldAspect && w == oldWidth && h == oldHeight) return
  if (ready && playing && !changed) time += dt
  changed = false
  oldWidth = w
  oldHeight = h
  oldAspect = aspect
  const distance = 9.27 * Math.pow(Math.max(1, 1.53 / aspect), 0.68)
  keys[1] = 1.94 - distance * Math.sin(0.035)
  keys[2] = -distance * Math.cos(0.035)
  const k = (((time + 7.4) % 54) * 12) / 54
  const yaw = key(k, 3),
    pitch = key(k, 4),
    fov = key(k, 5) * rad
  uniform("span", 11.6, 7.5, 11.6)
  uniform("kind", 0)
  uniform("origin", 0, 2, 0)
  uniform("offset", 0.39816198823973536, 0.6033986730035394, 0.5262760161422193)
  uniform("sun", sx, sy, sz)
  uniform("extinction", 36)
  uniform("erosion", 1.38)
  uniform("cells", 0)
  uniform("form", 1)
  uniform("field", 2)
  uniform("lighting", 3)
  uniform("history", 5)
  if (!ready) {
    prepare()
    ready = true
  }
  uniform("zenith", 0.009, 0.061, 0.185)
  uniform("horizon", 0.96, 0.69, 0.49)
  uniform("below", 0.047, 0.121, 0.248)
  uniform("direct", 4.84, 2.27, 0.89)
  uniform("sky", 0.24, 0.37, 0.65)
  uniform("bounce", 0.089, 0.105, 0.152)
  uniform("halo", 0.92)
  uniform("angles", yaw, pitch)
  uniform("eye", key(k, 0), key(k, 1), key(k, 2))
  uniform("fov", fov)
  uniform("subpixel", 0, 0)
  uniform("sequence", 0)
  uniform("blend", 0)
  uniform("quality", playing ? 0 : 2)
  uniform("roll", 0)
  uniform("flow", 0.36, 0.6, 0.32)
  uniform("diagnostic", 0)
  uniform("reveal", 1)
  uniform("cutPlane", 0)
  uniform("seconds", time * 1.6)
  uniform("scattering", 1)
  uniform("rays", 1)
  uniform("haze", 1.04)
  uniform("exposure", 0)
  Pass.draw(2, 4)
  const horizontal = sx * Math.sin(yaw) + sz * Math.cos(yaw)
  const depth = horizontal * Math.cos(pitch) + sy * Math.sin(pitch)
  const q = Math.max(0.01, depth) * 2 * Math.tan(fov * 0.5)
  const ratio = w > 0 && h > 0 ? f64(w) / h : f64(aspect)
  const u = 0.5 + (sx * Math.cos(yaw) - sz * Math.sin(yaw)) / (ratio * q)
  const v = 0.5 + (sy * Math.cos(pitch) - horizontal * Math.sin(pitch)) / q
  const edge = Math.min(Math.min(u, v), Math.min(1 - u, 1 - v))
  const energy = depth > 0 ? Math.min(1, Math.max(0, edge * 8)) * 0.92 * 1.54 : 0
  uniform("imageTex", 4)
  uniform("emitter", u, v)
  uniform("filtering", playing ? 0.74 : 0)
  uniform("shaft", Math.sqrt(4.84) * energy, Math.sqrt(2.27) * energy, Math.sqrt(0.89) * energy)
  Pass.draw(3)
  Pass.present()
}
