import { window, size, text } from "electrobun"
import { IndexedGeometry, RenderPass, Texture, prefersReducedMotion } from "electrobun/thunder"
import { bark, foliage, paintSprays, meadow, paintMeadow } from "./artwork"

// Remix the silhouette here. Each seed is repeatable across seasons.
const FIRST_SEED: u32 = 1850
const OAK_LIMBS = 15
const BIRCH_LIMBS = 20
const SUN_X: f32 = 0.87 // distance a ray travels left per unit of height
const SUN_Z: f32 = 0.48 // and toward the viewer

let seed: u32 = FIRST_SEED
let random: u32 = 0
let birch = false,
  autumn = false
let age: f32 = 1,
  clock: f32 = 0,
  wind: f32 = 0.19
let stage = 0,
  recolor = true
let meadowStep = 0,
  skyReady = false
let sprayRow = 0

function vary(lo: f32, hi: f32): f32 {
  random = random * 1664525 + 1013904223
  return lo + ((hi - lo) * f32(random >> 8)) / 16777216
}
function clamp(t: f32): f32 {
  return Mathf.min(1, Mathf.max(0, t))
}

class Point {
  constructor(
    public x: f32,
    public y: f32,
    public z: f32,
    public r: f32 = 0
  ) {}
}

class Stem {
  path: Point[] = []
  constructor(
    public sides: i32,
    public offset: f32 = vary(0, 0.46)
  ) {}
}

class Spray extends Point {
  tile: i32 = i32(vary(0, 16))
  hue: f32 = vary(-0.15, 0.15)
  constructor(
    x: f32,
    y: f32,
    z: f32,
    r: f32,
    public angle: f32,
    public stretch: f32
  ) {
    super(x, y, z, r)
  }
}

class Limb {
  stems: Stem[] = []
  leaves: Spray[] = []
  wood: IndexedGeometry | null = null
  crown: IndexedGeometry | null = null
  constructor(
    public base: Point,
    public depth: f32,
    public phase: f32
  ) {}

  dispose(): void {
    const w = this.wood,
      c = this.crown
    if (w) w.dispose()
    if (c) c.dispose()
  }
}

const limbs: Limb[] = []
const origin = new Point(0, 0, 0)
let trunk = new Limb(origin, 0, 0)
let height: f32 = 0,
  halfWidth: f32 = 0

// Work in tree coordinates, +Y toward the sky, +Z toward the viewer.
// Branches kink between forks. Short internodes carry the terminal sprays.
function shoot(limb: Limb, start: Point, bearing: f32, reach: f32, rise: f32, radius: f32, order: i32): void {
  const segments = order == 1 ? 10 : order == 2 ? 6 : 4
  const stem = new Stem(order == 1 ? 7 : order == 2 ? 5 : 3)
  limb.stems.push(stem)
  let x = start.x,
    y = start.y,
    z = start.z
  let angle = bearing
  let side: f32 = vary(-1, 1) < 0 ? 1 : -1
  const arch: f32 = (birch ? 0.32 : -0.21) * reach
  for (let i = 0; i <= segments; i++) {
    const t = f32(i) / f32(segments)
    if (i > 0) {
      angle += vary(-0.34, 0.34)
      const step: f32 = (reach * vary(0.72, 1.27)) / f32(segments)
      x += step * Mathf.cos(angle)
      z += step * Mathf.sin(angle)
      y += (rise + arch * (1 - 2 * t) + vary(-0.43, 0.43) * reach) / f32(segments)
    }
    const r: f32 = radius * (1 - 0.89 * t) * (i == 0 ? 1.25 : vary(0.9, 1.08))
    const p = new Point(x, y, z, r)
    stem.path.push(p)
    if (order < 3 && (i >= segments / 2 - 1 || (i == 2 && order == 1))) {
      const fork = angle + side * vary(0.36, 1.6)
      side = -side
      const length: f32 =
        (order == 1 ? 0.148 : 0.082) * vary(0.6, 1.22) * (birch ? 0.72 : 1) * (1.15 - 0.33 * t)
      const lift = order == 1 ? vary(0.036, 0.164) : vary(-0.023, 0.087)
      const up: f32 = birch ? (order == 1 ? vary(-0.061, 0.071) : vary(-0.1, 0.012)) : lift
      shoot(limb, p, fork, length, up, Mathf.max(0.0014, r * 0.56), order + 1)
    }
    if (order == 3 && i >= 2) {
      const size: f32 = (birch ? 0.037 : 0.053) * vary(0.72, 1.12)
      const tilt: f32 = (birch ? 3.14 : 0) + vary(-1.68, 1.68)
      const stretch = birch ? vary(0.82, 1.31) : vary(0.75, 1.03)
      limb.leaves.push(new Spray(x, y, z, size, tilt, stretch))
      height = Mathf.max(height, y + size * 1.2)
      halfWidth = Mathf.max(halfWidth, Mathf.abs(x) + size * 1.3)
    }
  }
}

function growModel(): void {
  random = seed
  for (let i = 0; i < limbs.length; i++) limbs[i].dispose()
  limbs.length = 0
  // Reclaim discarded meshes before allocating another tree under the
  // 16 MiB guest limit. Reuse the large, fixed-size texture buffers.
  __collect()
  height = 0
  halfWidth = 0
  trunk = new Limb(origin, 0, 0)
  limbs.push(trunk)
  const bole = new Stem(14)
  trunk.stems.push(bole)
  const n = birch ? BIRCH_LIMBS : OAK_LIMBS
  const length: f32 = birch ? 0.995 : 0.686
  const radius: f32 = birch ? 0.018 : 0.034
  let angle = vary(-0.42, 0.42) + 0.65
  let x: f32 = 0,
    z: f32 = 0
  for (let i = -6; i < n; i++) {
    const t = f32(i) / f32(n)
    const y = i < 0 ? f32(i + 6) * 0.032 : 0.192 + (length - 0.192) * t
    if (i > -6) {
      x += vary(-0.01, 0.01) * (birch ? 0.56 : 1)
      z += vary(-0.009, 0.009)
    }
    const r: f32 = radius * (i < 0 ? 1.03 + 0.78 * Mathf.exp(-y * 42) : Mathf.sqrt(1 - t) * (0.96 - 0.57 * t))
    const p = new Point(x, y, z, r)
    bole.path.push(p)
    if (i < 0) continue
    // Rotate successive branches around the leader by the golden angle.
    angle += 2.4 + vary(-0.31, 0.31)
    const extent: f32 = (birch ? 0.202 : 0.466) * Mathf.sqrt(1 - t * t) * vary(0.79, 1.15)
    const rise: f32 = (birch ? 0.194 : 0.145) + vary(-0.092, 0.103)
    const limb = new Limb(p, z + 0.6 * extent * Mathf.sin(angle), angle)
    limbs.push(limb)
    shoot(limb, p, angle, extent, rise, r * vary(0.48, 0.74), 1)
  }
  // A splayed root collar carries the trunk into the soil.
  for (let j = 0; j < 11; j++) {
    const root = new Stem(6)
    trunk.stems.push(root)
    const a = f32(j) * 0.571 + vary(-0.21, 0.21),
      span = radius * vary(1.86, 3.2)
    for (let i = 0; i <= 6; i++) {
      const t = f32(i) / 6,
        s = a + vary(-0.095, 0.095)
      root.path.push(
        new Point(
          span * t * Mathf.cos(s),
          radius * (1.87 * Mathf.exp(-5 * t) - 0.15),
          span * t * Mathf.sin(s),
          radius * 0.65 * (1 - t * 0.94)
        )
      )
    }
  }
  limbs.sort((a: Limb, b: Limb): i32 => (a.depth < b.depth ? -1 : a.depth > b.depth ? 1 : 0))
}

// Integrate optical depth along parallel light rays. This small light-space
// grid lets one spray shade its neighbours, trunk and lower boughs.
const W = 84,
  H = 52
const density = new Float32Array(W * W * H)
function sunGrid(): void {
  density.fill(0)
  for (let i = 0; i < limbs.length; i++) {
    const leaves = limbs[i].leaves
    for (let j = 0; j < leaves.length; j++) {
      const s = leaves[j],
        u = (s.x + SUN_X * s.y) * 32 + 25,
        v = (s.z - SUN_Z * s.y) * 32 + 48
      const offset = min(H - 1, max(0, i32(s.y * 36))) * W * W
      for (let y = max(0, i32(v) - 2); y <= min(W - 1, i32(v) + 2); y++) {
        for (let x = max(0, i32(u) - 2); x <= min(W - 1, i32(u) + 2); x++) {
          const k: f32 = 1 - ((f32(x) - u) * (f32(x) - u) + (f32(y) - v) * (f32(y) - v)) / (s.r * s.r * 1890)
          if (k > 0) unchecked((density[offset + y * W + x] += k))
        }
      }
    }
  }
  // Accumulate top to bottom. The three nested dimensions are contiguous.
  const base = density.dataStart
  let p = base + (H - 1) * W * W * 4
  while (p > base) {
    p -= 4
    store<f32>(p, load<f32>(p) + load<f32>(p + W * W * 4))
  }
}
function exposure(x: f32, y: f32, z: f32): f32 {
  const u = min(W - 1, max(0, i32((x + SUN_X * y) * 32 + 25.5)))
  const v = min(W - 1, max(0, i32((z - SUN_Z * y) * 32 + 48.5)))
  const h = min(H - 1, max(0, i32(y * 36 + 0.9)))
  return 1 / (1 + density[(h * W + v) * W + u] * 0.64)
}

class Mesh {
  vertices: Float32Array
  indices: Uint32Array
  count: i32 = 0
  index: i32 = 0
  constructor(n: i32, faces: i32) {
    this.vertices = new Float32Array(n * 11)
    this.indices = new Uint32Array(faces * 6)
  }
  point(x: f32, y: f32, z: f32, r: f32, g: f32, b: f32, u: f32, v: f32): void {
    const a = this.vertices
    const i = this.count++ * 11
    a[i] = x
    a[i + 1] = y
    a[i + 2] = z
    a[i + 3] = r
    a[i + 4] = g
    a[i + 5] = b
    a[i + 8] = 1
    a[i + 9] = u
    a[i + 10] = v
  }
  quad(a: i32, b: i32, c: i32, d: i32): void {
    const q = this.indices
    q[this.index++] = a
    q[this.index++] = b
    q[this.index++] = c
    q[this.index++] = a
    q[this.index++] = c
    q[this.index++] = d
  }
  bake(): IndexedGeometry {
    return new IndexedGeometry(this.vertices, this.indices)
  }
}

// Connect tapering cross-sections. Carry a tangent around bends so the
// bark follows the branch, with a collar where a side limb meets its parent.
function woodMesh(limb: Limb): IndexedGeometry {
  let count = 0,
    faces = 0
  for (let j = 0; j < limb.stems.length; j++) {
    const s = limb.stems[j]
    count += (s.sides + 1) * s.path.length
    faces += s.sides * (s.path.length - 1)
  }
  const mesh = new Mesh(count, faces)
  for (let j = 0; j < limb.stems.length; j++) {
    const s = limb.stems[j],
      steps = s.path.length - 1
    let ax: f32 = 0,
      ay: f32 = 0,
      az: f32 = 1
    for (let i = 0; i <= steps; i++) {
      const p = s.path[i],
        start = s.path[max(0, i - 1)],
        end = s.path[min(steps, i + 1)]
      const dx = end.x - start.x,
        dy = end.y - start.y,
        dz = end.z - start.z
      const inv: f32 = 1 / Mathf.max(0.00001, Mathf.sqrt(dx * dx + dy * dy + dz * dz))
      const bx = dy * az - dz * ay,
        by = dz * ax - dx * az,
        bz = dx * ay - dy * ax
      const scale: f32 = 1 / Mathf.max(0.00001, Mathf.sqrt(bx * bx + by * by + bz * bz))
      ax = (by * dz - bz * dy) * inv * scale
      ay = (bz * dx - bx * dz) * inv * scale
      az = (bx * dy - by * dx) * inv * scale
      const sun = exposure(p.x, p.y, p.z)
      for (let k = 0; k <= s.sides; k++) {
        const t = f32(k) / f32(s.sides)
        const a = Mathf.cos(t * 6.283185),
          b = Mathf.sin(t * 6.283185) * scale
        const nx = a * ax + b * bx,
          ny = a * ay + b * by,
          nz = a * az + b * bz
        const diffuse = clamp((ny - nx * SUN_X + nz * SUN_Z) * 0.72)
        const lit = diffuse * (0.17 + 0.62 * sun)
        const shade: f32 = (birch ? 0.51 : 0.32) + 0.087 * ny + 0.1 * sun
        const r: f32 = p.r * (1 + 0.068 * Mathf.sin(31.416 * t + s.offset))
        mesh.point(
          p.x + nx * r,
          p.y + ny * r,
          p.z + nz * r,
          shade + lit,
          shade + lit * 0.96,
          shade * 1.14 + lit * 0.69,
          s.offset + t * 0.54,
          f32(i) / f32(steps)
        )
        if (k > 0 && i > 0) {
          const q = mesh.count - 1
          mesh.quad(q, q - 1, q - s.sides - 2, q - s.sides - 1)
        }
      }
    }
  }
  return mesh.bake()
}

function crownMesh(limb: Limb): IndexedGeometry {
  const leaves = limb.leaves
  leaves.sort((a: Spray, b: Spray): i32 => (a.z < b.z ? -1 : a.z > b.z ? 1 : 0))
  const mesh = new Mesh(leaves.length * 4, leaves.length)
  for (let j = 0; j < leaves.length; j++) {
    const s = leaves[j],
      c = Mathf.cos(s.angle) * s.r,
      d = Mathf.sin(s.angle) * s.r
    const u = f32(s.tile & 3) * 0.25,
      v = f32(s.tile >> 2) * 0.25
    for (let k = 0; k < 4; k++) {
      const right = k == 1 || k == 2,
        top = k < 2
      const h: f32 = right ? 1 : -1,
        w = top ? s.stretch : -s.stretch * 0.76
      const x = s.x + c * h + d * w,
        y = s.y - d * h + c * w
      const sun = exposure(x, y, s.z)
      const ambient: f32 = 0.19 + 0.18 * clamp(y) + 0.05 * s.hue
      const light = sun * (0.66 + 0.22 * s.hue)
      const r: f32 = autumn ? ambient * 1.62 + light * 1.28 : ambient * 0.64 + light * (0.91 + s.hue)
      const g = autumn ? ambient * (0.79 + s.hue) + light * (0.74 + 1.9 * s.hue) : ambient * 0.94 + light * 0.95
      const b = autumn ? ambient * 0.32 + light * 0.11 : ambient * 0.6 + light * 0.19
      mesh.point(x, y, s.z, r, g, b, u + (right ? 0.25 : 0), v + (top ? 0 : 0.25))
    }
    const q = j * 4
    mesh.quad(q, q + 1, q + 2, q + 3)
  }
  return mesh.bake()
}

// Project the same canopy density onto a foreshortened patch of meadow.
// A diffuse penumbra becomes a much smaller, darker contact shadow at the roots.
const shadePixels = new Uint8Array(448 * 128 * 4)
const shadeMap = new Texture(448, 128, shadePixels)
function shadow(): void {
  shadeMap.dispose()
  let pixel = 0
  for (let j = 0; j < 128; j++)
    for (let i = 0; i < 448; i++) {
      const x = f32(i) / 224 - 0.45,
        z = f32(j) / 64 - 1.28
      const u = x * 32 + 25,
        v = z * 32 + 48
      const k = i32(v) * W + i32(u),
        a = u - Mathf.floor(u),
        b = v - Mathf.floor(v)
      const row = unchecked(density[k]) * (1 - a) + unchecked(density[k + 1]) * a
      const next = unchecked(density[k + W]) * (1 - a) + unchecked(density[k + W + 1]) * a
      const cover = row * (1 - b) + next * b
      const canopy = cover / (2.5 + cover)
      const trunk: f32 = 1 / (1 + (x * x + z * z) * (birch ? 85 : 36))
      const edge = f32(min(min(i, 447 - i), min(j, 127 - j)))
      const base =
        clamp(edge * 0.08) * clamp(0.52 * canopy + 0.49 * trunk + 0.14 * clamp(1 - 4 * (x * x + z * z)))
      unchecked((shadePixels[pixel++] = 10))
      unchecked((shadePixels[pixel++] = 28))
      unchecked((shadePixels[pixel++] = 27))
      unchecked((shadePixels[pixel++] = u8(base * 255)))
    }
}

function groundCover(): Texture {
  const pixels = new Uint8Array(320 * 80 * 4)
  random = 275
  for (let i = 0; i < 718; i++) {
    const x = vary(16, 304),
      lean = vary(-0.29, 0.62)
    const distance = Mathf.abs(x - 160) / 145
    const height = i32(vary(4, 22) * (1.22 - distance * 0.7))
    const light = vary(0, 1) * (0.49 + distance * 0.12)
    const y = i32(vary(46, 69))
    for (let j = 0; j < height; j++) {
      const index = ((y - j) * 320 + i32(x + lean * f32(j))) * 4
      const v = light * (0.5 + (0.58 * f32(j)) / f32(height))
      pixels[index] = u8(18 + 136 * v)
      pixels[index + 1] = u8(30 + 140 * v)
      pixels[index + 2] = u8(13 + 39 * v)
      pixels[index + 3] = u8(218 * clamp(1.18 - distance) * clamp(f32(i32(69) - y) * 0.09))
    }
  }
  return new Texture(320, 80, pixels)
}

// A sky and grass gradient is visible as soon as the first native frame
// arrives. The worker replaces it once the landscape texture is complete.
function horizon(): Texture {
  const data = new Uint8Array(256 * 4)
  for (let i = 0; i < 256; i++) {
    const t = f32(i) / 182
    const grass = clamp((t - 1) * 2.5)
    data[i * 4] = u8(t < 1 ? 90 + t * 148 : 162 - grass * 103)
    data[i * 4 + 1] = u8(t < 1 ? 156 + t * 75 : 166 - grass * 90)
    data[i * 4 + 2] = u8(t < 1 ? 199 + t * 14 : 86 - grass * 52)
    data[i * 4 + 3] = 255
  }
  return new Texture(1, 256, data)
}

const pass = new RenderPass(0xdce8cb)
const m = new Float32Array(16)
let textureBirch = false
let sky: Texture | null = null,
  preview: Texture | null = null
let barkMap: Texture | null = null
let field: IndexedGeometry | null = null
let grass: Texture | null = null

function quad(): IndexedGeometry {
  const mesh = new Mesh(4, 1)
  mesh.point(-1, 1, 0, 1, 1, 1, 0, 0)
  mesh.point(1, 1, 0, 1, 1, 1, 1, 0)
  mesh.point(1, -1, 0, 1, 1, 1, 1, 1)
  mesh.point(-1, -1, 0, 1, 1, 1, 0, 1)
  mesh.quad(0, 1, 2, 3)
  return mesh.bake()
}

// The native interpreter has a per-call work limit. Generate one component
// at a time, keeping the tree interactive while we paint the distant hills.
// The browser runs the same steps in its first worker frame.
function prepare(): bool {
  if (!sky) {
    field = quad()
    grass = groundCover()
    sky = meadow()
    if (isDefined(SPARK_NATIVE)) preview = horizon()
  }
  if (stage == 0) {
    growModel()
    stage = 1
  } else if (stage == 1) {
    sunGrid()
    stage = 2
  } else if (stage == 2) {
    shadow()
    stage = 3
  } else if (stage == 3) {
    if (!barkMap || textureBirch != birch) {
      const old = barkMap
      if (old) old.dispose()
      barkMap = bark(birch)
      textureBirch = birch
      sprayRow = 0
      foliage.dispose()
    }
    stage = 4
  } else if (stage == 4) {
    for (let i = 0; i < limbs.length; i++) limbs[i].wood = woodMesh(limbs[i])
    stage = 5
    recolor = true
  } else if (sprayRow < 4) {
    paintSprays(birch, sprayRow++)
  } else if (recolor) {
    __collect()
    for (let i = 0; i < limbs.length; i++) {
      const limb = limbs[i]
      if (!limb.leaves.length) continue
      const old = limb.crown
      if (old) old.dispose()
      limb.crown = crownMesh(limb)
    }
    recolor = false
  } else if (!skyReady) {
    skyReady = paintMeadow(sky!, meadowStep++)
    if (skyReady && preview) preview!.dispose()
  } else return true
  return false
}

function labels(): void {
  text("treeName", birch ? "Birch" : "Field oak")
  text("seasonName", autumn ? "Autumn" : "Summer")
  text("seedLabel", "Seed " + seed.toString())
}
let lastWind = -101
function showWind(): void {
  const speed = i32(Mathf.round(wind * 100))
  if (speed == lastWind) return
  text("windLabel", speed == 0 ? "Calm" : abs(speed).toString() + (speed > 0 ? "% east" : "% west"))
  lastWind = speed
}
export function start(): void {
  window("Tree Studio")
  size(1120, 740)
  labels()
  showWind()
}
export function grow(): void {
  age = 0
}
export function season(): void {
  autumn = !autumn
  recolor = true
  labels()
}
export function species(): void {
  birch = !birch
  stage = 0
  labels()
}
export function nextSeed(): void {
  seed++
  stage = 0
  labels()
}

export function frame(dt: f32, ratio: f32, dx: f32, dy: f32, pressed: i32): void {
  if (isDefined(SPARK_NATIVE)) prepare()
  else while (!prepare()) {}
  const still = prefersReducedMotion()
  if (!still) clock += dt
  wind = Mathf.max(-1, Mathf.min(1, wind + dx * 0.004))
  showWind()
  age = still ? 1 : clamp(age + dt * 0.37)
  m.fill(0)
  const scale = Mathf.min(1.56 / height, (0.905 * ratio) / halfWidth)
  // Raise the horizon on narrower screens to keep the crown centered.
  const shift: f32 = 0.34 * clamp((1.5 - scale * height) * 1.7)
  m[0] = Mathf.max(1 + shift, (1.77778 / ratio) * (1 - shift))
  m[6] = 0.99 * shift
  m[7] = shift
  m[13] = shift
  m[5] = 1
  m[14] = 0.99
  m[15] = 1
  pass.draw(field!, m, 0xffffff, true, null, null, skyReady ? sky : preview)
  m[6] = 0
  m[7] = 0
  const rootY: f32 = (shift - 0.69) / (1 - 0.69 * shift)
  // Leave room for gusts on a phone. Each limb shears about its own fork,
  // while the shared trunk shear carries the fork with it.
  const strength = wind * clamp(((ratio / scale - halfWidth) * 9) / height)
  const sway = strength * (0.042 + 0.024 * Mathf.sin(clock * 1.7))
  const stem = clamp(age * 1.72)
  m[0] = (scale * age) / ratio
  m[5] = scale * age * 0.142
  m[12] = 0.55 * m[0]
  m[13] = rootY + 0.28 * m[5]
  m[14] = 0.95
  if (stage >= 5) pass.draw(field!, m, 0xffffff, true, null, null, shadeMap, stem, true)
  for (let layer = 0; layer < 2; layer++) {
    for (let j = 0; j < limbs.length; j++) {
      const limb = limbs[j]
      const leaf = layer == 1
      const geometry = leaf ? limb.crown : limb.wood
      if (!geometry) continue
      const p = limb.base
      const birth: f32 = 0.08 + p.y * 0.46
      const size: f32 = limb == trunk ? stem : clamp((age - birth) * 2.4)
      const fade = leaf ? clamp((age - birth - 0.29) * 6) : 1
      if (size <= 0 || fade <= 0) continue
      const bend: f32 =
        limb == trunk
          ? f32(0)
          : strength *
            (0.035 * Mathf.sin(clock * 2.36 + limb.phase) + 0.015 * Mathf.sin(clock * 4.13 + 0.5 * limb.phase))
      m[0] = (scale * size) / ratio
      const flutter: f32 = leaf ? 0.009 * strength * Mathf.sin(clock * 5.7 + limb.phase * 2) : 0
      m[4] = (scale * size * (sway + bend + flutter)) / ratio
      m[5] = scale * size
      m[10] = -0.46 * size
      m[12] = (scale * ((p.x + sway * p.y) * (stem - size) - (bend + flutter) * p.y * size)) / ratio
      m[13] = rootY + scale * p.y * (stem - size)
      m[14] = 0.5 - 0.46 * p.z * (stem - size)
      pass.draw(geometry, m, 0xffffff, true, null, null, leaf ? foliage : barkMap, fade, leaf)
    }
  }
  m[0] = (scale * (birch ? 0.101 : 0.148)) / ratio
  m[4] = 0
  m[5] = m[0] * ratio * 0.32
  m[12] = 0
  m[13] = rootY + 0.059 * m[5]
  m[14] = 0.04
  pass.draw(field!, m, 0xffffff, true, null, null, grass, 1, true)
  pass.present()
}
