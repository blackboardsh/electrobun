// A Spark / Thunder port of Lovis Odin's Cloud Lab.
// https://github.com/lovisdotio/cloud-lab/blob/ca81df11147cdfc32b9a65cac83fc8c7dc6e5ba3/examples/index.html
// See artwork.ts for the original GLSL, formation recipes and MIT license.
import * as shaders from "./shaders"
import { window, size, text, signal, value, setValue, waitForSceneInput, requestSceneFrame } from "electrobun"
import {
  Pass,
  pixelWidth,
  pixelHeight,
  prefersReducedMotion,
  pointerX,
  pointerY,
  surfaceWidth,
  surfaceHeight,
  wheelDelta,
  secondaryDown,
  keyDown,
  Key,
} from "electrobun/thunder"
import {
  volume,
  bake,
  trace,
  finish,
  pointVertex,
  pointFragment,
  lobes,
  generate,
  offset,
  families,
  lamps,
  paths,
  names,
  lights,
} from "./artwork"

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
const form = new Uint8Array(112 * 80 * 112)
let sliceStart = 0, formKind = -1, formSeed: u32 = 0
function scaffold(data: Uint8Array, first: i32, end: i32): void {
  const sx = 112 / family[0],
    sy = 80 / family[1],
    sz = 112 / family[2],
    gain = 127.5 / 0.84
  for (let p = 0; p < lobes.length; p += 7) {
    const cx = lobes[p] * sx + 55.5,
      cy = (lobes[p + 1] - family[3]) * sy + 39.5,
      cz = lobes[p + 2] * sz + 55.5
    const rx = lobes[p + 3],
      ry = lobes[p + 4],
      rz = lobes[p + 5],
      width = lobes[p + 6] * gain
    const ax = rx * sx,
      ay = ry * sy,
      az = rz * sz,
      r = Math.min(rx, Math.min(ry, rz)),
      rel = 1 + Math.min(0.86, 0.49 / r)
    const x0 = max(0, i32(Math.floor(cx - ax * rel))),
      x1 = min(112, i32(Math.ceil(cx + ax * rel)) + 1)
    const y0 = max(0, i32(Math.floor(cy - ay * rel))),
      y1 = min(80, i32(Math.ceil(cy + ay * rel)) + 1)
    const z0 = max(0, i32(Math.floor(cz - az * rel))),
      z1 = min(112, i32(Math.ceil(cz + az * rel)) + 1)
    for (let z = max(first,z0); z < min(end,z1); z++)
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
}

// Camera.flight from examples/camera.mjs. Reframe the home knot on resize.
let kind = 0,
  cloudSeed: u32 = 18
let family = families[kind],
  lamp = lamps[3],
  keys = paths[kind]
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
function uniform(name: string, x: f64, y: f64 = 0, z: f64 = 0): void {
  Pass.uniform(name, f32(x), f32(y), f32(z))
}

// Expand the same seven deterministic f32 lattices on the GPU when running
// under the desktop interpreter. Each RGBA8 texel stores one little-endian f32.
function bakeCells(): void {
  const packed = new Float32Array(64 * 64 * 20)
  packed.set(f4,0)
  packed.set(f8,64)
  packed.set(f16,576)
  packed.set(f32s,4672)
  packed.set(w5,37440)
  packed.set(w11,37815)
  packed.set(w23,41808)
  Pass.volume(6,64,64,20,4,0,Uint8Array.wrap(packed.buffer))
  Pass.volume(0,96,96,96,4,1)
  Pass.program(5,shaders.noise())
  Pass.uniform("randoms",6)
  Pass.draw(5,0)
}

function prepare(): void {
  const header = "#version 300 es\n"
  if (isDefined(SPARK_NATIVE)) {
    Pass.program(0, shaders.fieldBake())
    Pass.program(1, shaders.lightBake())
    Pass.program(2, shaders.trace())
    Pass.program(3, shaders.finish())
    bakeCells()
  } else {
    Pass.program(0, header + "#define BUILD_FIELD\n" + volume + bake)
    Pass.program(1, header + volume + bake)
    Pass.program(2, header + volume + trace)
    Pass.program(3, header + finish)
    Pass.volume(0, 96, 96, 96, 4, 1, Uint8Array.wrap(cells.buffer))
  }
  Pass.target(4)
  Pass.target(5)
}

const ORBIT = 0,
  SUN = 1,
  FLY = 2
let mode = FLY,
  guided = true,
  pristine = false,
  playing = true,
  ready = false,
  row = 0
let pointReady = false,
  uploadPoints = true,
  assembly: f64 = 1
let sequence = 0
let waitingForInput = false
let changed = false,
  rebuild = true,
  relight = true,
  panel = 0
let time: f64 = 0,
  clock: f64 = 0,
  lead: f64 = 7.4,
  bearing: f64 = 56,
  elevation: f64 = 13
let wind: f64 = 1.6,
  lift: f64 = 0.6,
  shear: f64 = 0.36,
  swirl: f64 = 0.32,
  density: f64 = 1,
  erosion: f64 = 1.38,
  exposure: f64 = 0
let x: f64 = 0,
  y: f64 = 0,
  z: f64 = 0,
  yaw: f64 = 0,
  pitch: f64 = 0,
  fov: f64 = 0
let oldAspect: f32 = 0,
  oldWidth: f32 = 0,
  oldHeight: f32 = 0
let previous = 0,
  blockDrag = false,
  wasDown = false
function clamp(n: f64, a: f64, b: f64): f64 {
  return Math.min(b, Math.max(n, a))
}
function radius(): f64 {
  const a = family[4] - x,
    b = family[5] - y,
    c = family[6] - z
  return Math.sqrt(a * a + b * b + c * c)
}
function orbitAt(r: f64): void {
  x = family[4] - r * Math.sin(yaw) * Math.cos(pitch)
  y = family[5] - r * Math.sin(pitch)
  z = family[6] - r * Math.cos(yaw) * Math.cos(pitch)
}
function home(): void {
  pristine = true
  yaw = 0
  pitch = family[8]
  fov = family[9] * rad
  orbitAt(family[7] * Math.pow(Math.max(1, 1.53 / Math.max(0.01, oldAspect)), 0.68))
}
function camera(): void {
  const r = family[7] * Math.pow(Math.max(1, 1.53 / oldAspect), 0.68)
  if (pan != 0) {
    const phase = (clock * Math.PI) / 27
    yaw = pan * Math.sin(phase)
    pitch = family[8] + 0.063 * Math.sin(phase)
    fov = family[9] * rad
    orbitAt(r * (0.97 + 0.048 * Math.cos(phase)))
    return
  }
  keys[1] = family[5] - r * Math.sin(family[8])
  keys[2] = family[6] - r * Math.cos(family[8])
  const k = (((clock + lead) % 54) * 12) / 54
  x = key(k, 0)
  y = key(k, 1)
  z = key(k, 2)
  yaw = key(k, 3)
  pitch = key(k, 4)
  fov = key(k, 5) * rad
}
function menu(n: i32): void {
  panel = n
  syncControls(n)
  for (let i = 1; i <= 7; i++) signal("hide" + i.toString(), i == n ? 0 : 1)
}
// Controls can change the scene without sending it pointer or key input.
function invalidateScene(): void {
  changed = true
  if (waitingForInput && requestSceneFrame()) waitingForInput = false
}
function switchMode(n: i32): void {
  mode = n
  menu(0)
  invalidateScene()
  signal("orbiting", n == ORBIT ? 1 : 0)
  signal("aiming", n == SUN ? 1 : 0)
  signal("flying", n == FLY ? 1 : 0)
}
export function reset(): void {
  guided = false
  home()
  switchMode(ORBIT)
}
export function orbit(): void {
  guided = false
  const a = family[4] - x,
    b = family[5] - y,
    c = family[6] - z
  if (radius() < 0.35) home()
  else {
    yaw = Math.atan2(a, c)
    pitch = Math.atan2(b, Math.sqrt(a * a + c * c))
  }
  switchMode(ORBIT)
}
export function sun(): void {
  guided = false
  switchMode(SUN)
}
export function fly(): void {
  phase = clock = time = pan = 0
  playing = true
  text("label", "Pause")
  lead = 0
  guided = true
  pristine = false
  switchMode(FLY)
}
function move(forward: f64, side: f64, up: f64): void {
  pristine = guided = false
  if ((side != 0 || up != 0 || radius() - forward < 0.32 || mode != ORBIT) && mode != FLY)
    switchMode(FLY)
  x = clamp(x + forward * Math.sin(yaw) * Math.cos(pitch) + side * Math.cos(yaw), -47, 47)
  y = clamp(y + forward * Math.sin(pitch) + up, -47, 47)
  z = clamp(z + forward * Math.cos(yaw) * Math.cos(pitch) - side * Math.sin(yaw), -47, 47)
  changed = true
}
function aim(): void {
  const s = Math.tan(fov * 0.5),
    u = pointerX() * oldAspect * s,
    v = pointerY() * s
  const az = yaw + Math.atan2(u, Math.cos(pitch) - v * Math.sin(pitch))
  const alt = Math.asin(
    clamp((Math.sin(pitch) + v * Math.cos(pitch)) / Math.sqrt(1 + u * u + v * v), -1, 1),
  )
  const a = Math.round((Math.atan2(Math.sin(az), Math.cos(az)) / rad) * 10) / 10
  const b = Math.round(clamp(alt / rad, -35, 89) * 10) / 10
  if (a != bearing || b != elevation) {
    bearing = a
    elevation = b
    relight = changed = true
  }
}
function handleInput(dt: f64, dx: f64, dy: f64, down: bool): void {
  const shortcuts =
    (keyDown(Key.Space) ? 1 : 0) |
    (keyDown(Key.O) ? 2 : 0) |
    (keyDown(Key.L) ? 4 : 0) |
    (keyDown(Key.G) ? 8 : 0) |
    (keyDown(Key.R) ? 16 : 0) |
    (keyDown(Key.N) ? 32 : 0)
  const taps = shortcuts & ~previous
  previous = shortcuts
  if (taps & 1) toggle()
  if (taps & 2) orbit()
  if (taps & 4) sun()
  if (taps & 8) fly()
  if (taps & 16) reset()
  if (taps & 32) shuffle()
  const px = (pointerX() + 1) * surfaceWidth() * 0.5,
    py = (pointerY() + 1) * surfaceHeight() * 0.5
  if (down && !wasDown) {
    blockDrag = (py < 78 && px < 453) || (py > surfaceHeight() - 104 && px < 590) || panel != 0
    if (panel != 0 && (px > 490 || (px < 175 && panel >= 3)) && py > 86 && py < surfaceHeight() - 104)
      menu(0)
  }
  wasDown = down
  if (!blockDrag) {
    if (secondaryDown() || (mode == SUN && down)) aim()
    else if (dx != 0 || dy != 0) {
      const scale = (mode == ORBIT ? 3.4 : 1.74) / Math.max(1, surfaceHeight()),
        r = radius()
      yaw += scale * dx
      pitch = clamp(pitch - scale * dy, -1.553, 1.553)
      if (mode == ORBIT) orbitAt(r)
      pristine = guided = false
      changed = true
    }
  }
  if (!down) blockDrag = false
  if (wheelDelta() != 0)
    move(
      clamp(-wheelDelta() * 0.0035, -0.68, 0.68) *
        (mode == ORBIT ? Math.max(0.4, radius() * 0.24) : 0.84),
      0,
      0,
    )
  const f = i32(keyDown(Key.W)) - i32(keyDown(Key.S)),
    r = i32(keyDown(Key.D)) - i32(keyDown(Key.A)),
    u = i32(keyDown(Key.E)) - i32(keyDown(Key.Q))
  if (f || r || u) {
    if (mode != FLY) switchMode(FLY)
    const step = (dt * (keyDown(Key.Shift) ? 4.0 : 1.02) * family[7]) / 8.92
    move(step * f, step * r, step * u)
  }
}
export function start(): void {
  window("Cloud Lab")
  size(980, 600)
  switchMode(FLY)
  text("label", "Pause")
  text("cloud", names[kind])
  text("lighting", lights[3])
  text("seed", cloudSeed.toString())
}
export function toggle(): void {
  if (!ready) return
  playing = !playing
  invalidateScene()
  text("label", playing ? "Pause" : "Play")
}
export function clouds(): void {
  menu(panel == 1 ? 0 : 1)
}
export function openLights(): void {
  menu(panel == 2 ? 0 : 2)
}
export function adjust(): void {
  menu(panel == 3 ? 0 : 3)
}
export function shuffle(): void {
  cloudSeed = 1664525 * cloudSeed + 1013904223
  text("seed", cloudSeed.toString())
  rebuild = true
  invalidateScene()
}
function choose(n: i32): void {
  kind = n
  family = families[n]
  keys = paths[n]
  text("cloud", names[n])
  rebuild = true
  reset()
}
function lightAt(n: i32): void {
  lamp = lamps[n]
  bearing = lamp[0]
  elevation = lamp[1]
  text("lighting", lights[n])
  menu(0)
  relight = true
  invalidateScene()
}
// Sun gate, Updraft, Mesocyclone, Solar tide, Standing wave and Cathedral.
// Values follow Cloud Lab's examples/experiences.mjs.
const tours: f64[][] = [
  // family, light, wind, lift, shear, swirl, lead, pan, pace, phase
  [0, 3, 1.6, 0.6, 0.36, 0.32, 7.4, 0, 1, 0],
  [1, 2, 18, 1.85, 1.6, 0.75, 0, 0.31, 1, 0],
  [6, 5, 10, 0.42, 0.7, 1.85, 0, -0.45, 1, 0],
  [7, 4, 4.6, 1.36, 1.78, 0.19, 1.8, 0, 2.85, 2],
  [3, 6, 8, 1.7, 0.6, 0.7, 2, 0, 1, 0],
  [4, 3, 2.5, 0.85, 0.5, 1.3, 3.7, 0, 1, 0],
]
let phase: f64 = 0,
  pan: f64 = 0,
  pace: f64 = 1,
  rays: f64 = 1,
  haze: f64 = 1,
  scattering: f64 = 1
let diagnostic = 0,
  section: f64 = 0,
  compare: f64 = 1
function tour(index: i32): void {
  const t = tours[index]
  cloudSeed = 18
  text("seed", "18")
  choose(i32(t[0]))
  lightAt(i32(t[1]))
  fly()
  wind = t[2]
  lift = t[3]
  shear = t[4]
  swirl = t[5]
  lead = t[6]
  pan = t[7]
  pace = t[8]
  phase = t[9] * wind
  time = phase
  density = 1
  erosion = 1.38
  exposure = 0
  haze = 1
  rays = 1
  scattering = 1
  if (index == 2) {
    bearing = -55
    elevation = 15
    exposure = 0.52
  }
  signal("inspecting", 0)
  diagnostic = 0
  compare = assembly = 1
  section = 0
}
export function motion(): void {
  menu(panel == 4 ? 0 : 4)
}
export function gate(): void {
  tour(0)
}
export function updraft(): void {
  tour(1)
}
export function vortex(): void {
  tour(2)
}
export function tide(): void {
  tour(3)
}
export function wave(): void {
  tour(4)
}
export function vault(): void {
  tour(5)
}
export function seek(): void {
  if (panel != 4) return
  clock = clamp(range("timeline", clock * 100) * 0.01, 0, 54)
  time = (clock * wind) / pace + phase
  playing = false
  guided = true
  pristine = false
  mode = FLY
  invalidateScene()
  text("label", "Play")
  signal("orbiting", 0)
  signal("aiming", 0)
  signal("flying", 1)
}
export function flow(): void {
  menu(panel == 5 ? 0 : 5)
}
export function illumination(): void {
  menu(panel == 6 ? 0 : 6)
}
export function inspect(): void {
  menu(panel == 7 ? 0 : 7)
}
function inspectPass(n: i32): void {
  diagnostic = n
  compare = 1
  section = n == 1 ? 0.5 : n == 6 ? 0.435 : n == 2 ? 0.43 : 0
  signal("inspecting", n == 0 ? 0 : 1)
  invalidateScene()
  menu(n == 0 ? 0 : 7)
}
export function ellipsoids(): void {
  inspectPass(5)
}
export function voxels(): void {
  inspectPass(6)
}
export function distanceField(): void {
  inspectPass(1)
}
export function erosionPass(): void {
  inspectPass(2)
}
export function shadows(): void {
  inspectPass(3)
}
export function scatteringPass(): void {
  inspectPass(4)
}
export function composite(): void {
  inspectPass(0)
}
function setRange(name: string, v: f64): void {
  setValue(name, i32(Math.round(v)).toString())
}
function syncControls(n: i32): void {
  if (n == 3) {
    setRange("density", density * 100)
    setRange("erosion", erosion * 100)
    setRange("wind", wind * 10)
    setRange("exposure", exposure * 100)
    setValue("seedField", cloudSeed.toString())
  }
  if (n == 4) setRange("timeline", (clock % 54) * 100)
  if (n == 5) {
    setRange("pace", pace * 100)
    setRange("shear", shear * 100)
    setRange("lift", lift * 100)
    setRange("swirl", swirl * 100)
  }
  if (n == 6) {
    setRange("haze", haze * 100)
    setRange("rays", rays * 100)
    setRange("scattering", scattering * 100)
    setRange("bearing", bearing * 10)
    setRange("elevation", elevation * 10)
  }
  if (n == 7) {
    setRange("compare", compare * 100)
    setRange("section", section * 1000)
    setRange("assembly", assembly * 100)
  }
}
export function setSeed(): void {
  const s = value("seedField")
  if (s.length == 0 || s.length > 10) return
  for (let i = 0; i < s.length; i++) if (s.charCodeAt(i) < 48 || s.charCodeAt(i) > 57) return
  const next = U64.parseInt(s)
  if (next > 4294967295) return
  cloudSeed = u32(next)
  text("seed", cloudSeed.toString())
  rebuild = true
  invalidateScene()
}

function range(name: string, prev: f64): f64 {
  const val = F64.parseFloat(value(name))
  return isFinite(val) ? val : prev
}
export function tune(): void {
  invalidateScene()
  if (panel == 5) {
    pace = range("pace", pace * 100) * 0.01
    lift = range("lift", lift * 100) * 0.01
    shear = range("shear", shear * 100) * 0.01
    swirl = range("swirl", swirl * 100) * 0.01
    return
  }
  if (panel == 6) {
    rays = range("rays", rays * 100) * 0.01
    haze = range("haze", haze * 100) * 0.01
    scattering = range("scattering", scattering * 100) * 0.01
    const a = range("bearing", bearing * 10) * 0.1,
      b = range("elevation", elevation * 10) * 0.1
    if (a != bearing || b != elevation) relight = true
    bearing = a
    elevation = b
    return
  }
  if (panel == 7) {
    compare = range("compare", compare * 100) * 0.01
    section = range("section", section * 1000) * 0.001
    assembly = range("assembly", assembly * 100) * 0.01
    return
  }
  const d = range("density", density * 100) * 0.01,
    e = range("erosion", erosion * 100) * 0.01
  if (e != erosion) rebuild = true
  if (d != density) relight = true
  density = d
  erosion = e
  wind = range("wind", wind * 10) * 0.1
  exposure = range("exposure", exposure * 100) * 0.01
}
export function cloud0(): void {
  choose(0)
}
export function cloud1(): void {
  choose(1)
}
export function cloud2(): void {
  choose(2)
}
export function cloud3(): void {
  choose(3)
}
export function cloud4(): void {
  choose(4)
}
export function cloud5(): void {
  choose(5)
}
export function cloud6(): void {
  choose(6)
}
export function cloud7(): void {
  choose(7)
}
export function lamp0(): void {
  lightAt(0)
}
export function lamp1(): void {
  lightAt(1)
}
export function lamp2(): void {
  lightAt(2)
}
export function lamp3(): void {
  lightAt(3)
}
export function lamp4(): void {
  lightAt(4)
}
export function lamp5(): void {
  lightAt(5)
}
export function lamp6(): void {
  lightAt(6)
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  waitingForInput = false
  if (!isDefined(SPARK_NATIVE) && row < 96) {
    noise(row, row + 12)
    row += 12
    if (row < 96) return
  }
  const w = pixelWidth(),
    h = pixelHeight()
  if (!ready) {
    playing = !prefersReducedMotion()
    text("label", playing ? "Pause" : "Play")
  }
  const resized = aspect != oldAspect || w != oldWidth || h != oldHeight
  oldAspect = aspect
  oldWidth = w
  oldHeight = h
  if (pristine && resized) home()
  if (ready) handleInput(dt, dx, dy, pressed != 0)
  // Jitter and accumulate stationary frames, clearing history on interaction.
  if (changed || resized || (guided && playing)) sequence = 0
  if (!playing && sequence >= 16) {
    waitingForInput = waitForSceneInput()
    return
  }
  const write = 4 + (sequence % 2)
  const quality = playing ? (guided || changed ? 0 : 1) : 2
  if (ready && playing && !changed) {
    time += dt * wind
    clock += dt * pace
  }
  if (guided) camera()
  if (panel == 4 && playing) setRange("timeline", (clock % 54) * 100)
  changed = false
  const sx = Math.sin(bearing * rad) * Math.cos(elevation * rad),
    sy = Math.sin(elevation * rad),
    sz = Math.cos(bearing * rad) * Math.cos(elevation * rad)
  if (rebuild) {
    if (formKind != kind || formSeed != cloudSeed) {
      sliceStart = 0
      formKind = kind
      formSeed = cloudSeed
    }
    if (sliceStart == 0) {
      generate(kind, cloudSeed)
      form.fill(0)
      uploadPoints = true
    }
    // Keep each batch within the native interpreter's per-frame budget.
    const end = isDefined(SPARK_NATIVE) ? min(112,sliceStart+4) : 112
    scaffold(form,sliceStart,end)
    sliceStart = end
    if (end < 112) return
    sliceStart = 0
  }
  uniform("span", family[0], family[1], family[2])
  uniform("kind", kind)
  uniform("origin", 0, family[3], 0)
  uniform("offset", offset[0], offset[1], offset[2])
  uniform("sun", sx, sy, sz)
  uniform("extinction", family[10] * density)
  uniform("erosion", erosion)
  uniform("cells", 0)
  uniform("form", 1)
  uniform("field", 2)
  uniform("lighting", 3)
  uniform("history", 9 - write)
  if (!ready) {
    prepare()
    ready = true
  }
  if (rebuild) {
    const wrap = kind == 5 || kind == 7 ? 2 : 0
    Pass.volume(1, 112, 80, 112, 1, 0, form)
    Pass.volume(2, 160, 112, 160, 2, wrap)
    Pass.volume(3, 96, 72, 96, 4, wrap)
    Pass.draw(0, 2)
    rebuild = false
    relight = true
  }
  if (relight) {
    Pass.draw(1, 3)
    relight = false
  }
  uniform("zenith", lamp[2], lamp[3], lamp[4])
  uniform("horizon", lamp[5], lamp[6], lamp[7])
  uniform("below", lamp[8], lamp[9], lamp[10])
  uniform("direct", lamp[11], lamp[12], lamp[13])
  uniform("sky", lamp[14], lamp[15], lamp[16])
  uniform("bounce", lamp[17], lamp[18], lamp[19])
  uniform("halo", lamp[21])
  uniform("angles", yaw, pitch)
  uniform("eye", x, y, z)
  uniform("fov", fov)
  uniform(
    "subpixel",
    ((sequence * 0.754877666 + 0.5) % 1) - 0.5,
    ((sequence * 0.56984029 + 0.5) % 1) - 0.5,
  )
  uniform("sequence", (sequence * 0.61803398875) % 1)
  uniform(
    "blend",
    Math.min(playing ? Math.max(0.18, 0.91 - 0.037 * wind) : 1, f64(sequence) / (sequence + 1)),
  )
  uniform("quality", quality)
  uniform("roll", 0)
  uniform("flow", shear, lift, swirl)
  uniform("diagnostic", diagnostic)
  uniform("reveal", compare)
  uniform("cutPlane", section)
  uniform("seconds", time)
  uniform("scattering", scattering)
  uniform("rays", rays)
  uniform("haze", haze * lamp[20])
  uniform("exposure", exposure)
  Pass.draw(2, write)
  if (diagnostic >= 5) {
    if (!pointReady) {
      const header = "#version 300 es\n"
      if (isDefined(SPARK_NATIVE)) Pass.pointProgram(4, shaders.pointVertex(), shaders.pointFragment())
      else Pass.pointProgram(4, header + volume + pointVertex, header + pointFragment)
      pointReady = true
    }
    if (uploadPoints) {
      const points = new Float32Array(lobes.length)
      for (let i = 0; i < lobes.length; i++) points[i] = f32(lobes[i])
      Pass.instances(0, points, 7, 3, 3)
      uploadPoints = false
    }
    uniform("assembly", assembly)
    if (diagnostic == 5) Pass.additivePoints(4, write, 0, 14 * 160, lobes.length / 7)
    else Pass.additivePoints(4, write, 0, 160 * 112 * 160, 1)
  }
  const horizontal = sx * Math.sin(yaw) + sz * Math.cos(yaw)
  const depth = horizontal * Math.cos(pitch) + sy * Math.sin(pitch)
  const q = Math.max(0.01, depth) * 2 * Math.tan(fov * 0.5)
  const ratio = w > 0 && h > 0 ? f64(w) / h : f64(aspect)
  const u = 0.5 + (sx * Math.cos(yaw) - sz * Math.sin(yaw)) / (ratio * q)
  const v = 0.5 + (sy * Math.cos(pitch) - horizontal * Math.sin(pitch)) / q
  const edge = Math.min(Math.min(u, v), Math.min(1 - u, 1 - v))
  const energy =
    depth > 0 && (diagnostic == 0 || compare < 1)
      ? rays * haze * Math.min(1, Math.max(0, edge * 8)) * lamp[21] * 1.54
      : 0
  uniform("imageTex", write)
  uniform("emitter", u, v)
  uniform("filtering", quality == 0 ? 0.74 : 0)
  uniform(
    "shaft",
    Math.sqrt(lamp[11]) * energy,
    Math.sqrt(lamp[12]) * energy,
    Math.sqrt(lamp[13]) * energy,
  )
  Pass.draw(3)
  Pass.present()
  sequence++
  if (!playing && sequence >= 16) waitingForInput = waitForSceneInput()
}
