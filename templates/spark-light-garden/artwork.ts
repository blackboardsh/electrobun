// A CPU implementation of reciprocal holographic radiance cascades for Spark.
// Concepts from Freeman, Sannikov and Margel, https://arxiv.org/abs/2505.02041
// and Orion Reed's explanation, https://orionreed.github.io/radiance/reciprocal-hrc/
//
// Each line is a binary tree of intervals. A node connects the light leaving
// its left and right halves. The reverse traversal differentiates these
// connections with respect to emission. This computes both directions of
// transport together, including exactly the same interpolation in each.

const LEVELS: i32 = 6
export const SIZE: i32 = 1 << LEVELS
const ROWS = SIZE + 1
const scene = new StaticArray<f32>(SIZE * SIZE * 4)
const snapshot = new StaticArray<f32>(SIZE * SIZE * 4)
const field = new StaticArray<f32>(SIZE * SIZE * 3)

export function clearScene(): void {
  scene.fill(0)
}

// RGB is emitted radiance in linear space. Opacity absorbs the light that
// crosses this cell. An opaque source can still emit light in both directions.
export function setCell(x: i32, y: i32, r: f32, g: f32, b: f32, opacity: f32): void {
  if (u32(x) >= u32(SIZE) || u32(y) >= u32(SIZE)) return
  const i = 4 * (y * SIZE + x)
  scene[i] = r
  scene[i + 1] = g
  scene[i + 2] = b
  scene[i + 3] = Mathf.min(1, Mathf.max(0, opacity))
}

export function red(x: i32, y: i32): f32 { return field[3 * (y * SIZE + x)] }
export function green(x: i32, y: i32): f32 { return field[3 * (y * SIZE + x) + 1] }
export function blue(x: i32, y: i32): f32 { return field[3 * (y * SIZE + x) + 2] }

@unmanaged
class Ray {
  transmission: f32
  outLeftR: f32
  outLeftG: f32
  outLeftB: f32
  outRightR: f32
  outRightG: f32
  outRightB: f32
  inLeftR: f32
  inLeftG: f32
  inLeftB: f32
  inRightR: f32
  inRightG: f32
  inRightB: f32
}

// For a span of n columns there are SIZE / n groups, with 2n + 1 integer
// endpoint offsets per group. At span 1 all offsets share the same cell.
// Every group includes a dark opaque guard row. A ray can only move by
// one row per column, so it cannot cross a boundary without hitting it.
const RAY_COUNT = ROWS * ((2 * LEVELS + 2) * SIZE - 1)
const rays = new StaticArray<u8>(RAY_COUNT * offsetof<Ray>())
const starts = new StaticArray<i32>(SIZE + 1)
const weights = new StaticArray<f32>(5 * SIZE + 1)

@inline
function ray(index: i32): Ray {
  return changetype<Ray>(changetype<usize>(rays) + index * offsetof<Ray>())
}

// Join the two affine transfers. For example, light leaving the left end
// is a's emission plus the fraction of b's emission transmitted by a.
@inline
function join(p: Ray, a: Ray, b: Ray, w: f32): void {
  p.transmission += w * a.transmission * b.transmission
  p.outLeftR += w * (a.outLeftR + a.transmission * b.outLeftR)
  p.outLeftG += w * (a.outLeftG + a.transmission * b.outLeftG)
  p.outLeftB += w * (a.outLeftB + a.transmission * b.outLeftB)
  p.outRightR += w * (b.outRightR + b.transmission * a.outRightR)
  p.outRightG += w * (b.outRightG + b.transmission * a.outRightG)
  p.outRightB += w * (b.outRightB + b.transmission * a.outRightB)
}

// Transpose of join plus the connection at the split. An incoming beam
// reaches the near child directly and the far child through the near one.
// The connection contributes the sibling's outgoing light in either order.
@inline
function split(p: Ray, a: Ray, b: Ray, w: f32, measure: f32): void {
  const l: f32 = w * a.transmission, r: f32 = w * b.transmission
  a.inLeftR += w * p.inLeftR
  a.inLeftG += w * p.inLeftG
  a.inLeftB += w * p.inLeftB
  b.inRightR += w * p.inRightR
  b.inRightG += w * p.inRightG
  b.inRightB += w * p.inRightB
  a.inRightR += r * p.inRightR + measure * b.outLeftR
  a.inRightG += r * p.inRightG + measure * b.outLeftG
  a.inRightB += r * p.inRightB + measure * b.outLeftB
  b.inLeftR += l * p.inLeftR + measure * a.outRightR
  b.inLeftG += l * p.inLeftG + measure * a.outRightG
  b.inLeftB += l * p.inLeftB + measure * a.outRightB
}

function mergeLevel(span: i32, reverse: bool): void {
  const half = span >> 1
  const directions = half == 1 ? 1 : span + 1
  const childSize = directions * ROWS
  for (let slope = -span; slope <= span; slope++) {
    // Odd offsets have two possible midpoints. Give even offsets the
    // same variance (1/4 row squared) with a three-sample tent, except
    // at the extreme diagonals where only one midpoint is reachable.
    // At span 2 a straight connection preserves single-cell detail.
    const center = slope >> 1
    const odd = (slope & 1) != 0
    const straight = abs(slope) == span || (span == 2 && !odd)
    const first = straight || odd ? center : center - 1
    const last = straight ? center : center + 1
    for (let mid = first; mid <= last; mid++) {
      const w: f32 = straight ? 1 : odd ? 0.5 : mid == center ? 0.75 : 0.125
      const measure = weights[4 * span + slope] * w
      // All rows receive the same line measure. The midpoint choices are
      // symmetric, so a single table serves both halves and all groups.
      if (reverse && half > 1) weights[4 * half + mid] += measure
      let p = starts[span] + (slope + span) * ROWS
      let a = starts[half] + (half == 1 ? 0 : (mid + half) * ROWS)
      let b = starts[half] + childSize + (half == 1 ? 0 : (slope - mid + half) * ROWS)
      for (let x = 0; x < SIZE; x += span) {
        let z = mid < 0 ? mid + ROWS : mid
        for (let y = 0; y < ROWS; y++) {
          if (reverse) split(ray(p + y), ray(a + y), ray(b + z), w, measure)
          else join(ray(p + y), ray(a + y), ray(b + z), w)
          if (++z == ROWS) z = 0
        }
        p += (2 * span + 1) * ROWS
        a += 2 * childSize
        b += 2 * childSize
      }
    }
  }
}

const PASSES = 2 * LEVELS - 1
let axis: i32 = 2
let pass: i32 = 0

// Brush edits can continue while this particular scene is being solved.
export function beginSolve(): void {
  memory.copy(changetype<usize>(snapshot), changetype<usize>(scene), SIZE * SIZE * 16)
  axis = 0
  pass = 0
  let next = SIZE * ROWS
  for (let span = 2; span <= SIZE; span <<= 1) {
    starts[span] = next
    next += (SIZE / span) * (2 * span + 1) * ROWS
  }
  // Crofton line measure in slope coordinates, including the cell path
  // length at source and receiver. For slope u the factors combine to
  // du / (2 pi sqrt(1 + u*u)). Share the diagonals between the two axes.
  for (let s = -SIZE; s <= SIZE; s++) {
    const u = f32(s) / f32(SIZE)
    const width: f32 = abs(s) == SIZE ? 0.5 : 1
    weights[4 * SIZE + s] = width / (2 * Mathf.PI * f32(SIZE) * Mathf.sqrt(1 + u * u))
  }
}

function seedAxis(): void {
  rays.fill(0)
  weights.fill(0, 0, 3 * SIZE)
  for (let x = 0; x < SIZE; x++) {
    for (let y = 0; y < SIZE; y++) {
      const i = 4 * (axis == 0 ? y * SIZE + x : x * SIZE + y)
      const cell = ray(x * ROWS + y)
      cell.transmission = 1 - snapshot[i + 3]
      cell.outLeftR = cell.outRightR = snapshot[i]
      cell.outLeftG = cell.outRightG = snapshot[i + 1]
      cell.outLeftB = cell.outRightB = snapshot[i + 2]
    }
  }
}

function collectAxis(): void {
  for (let x = 0; x < SIZE; x++) {
    for (let y = 0; y < SIZE; y++) {
      const i = 3 * (axis == 0 ? y * SIZE + x : x * SIZE + y)
      const cell = ray(x * ROWS + y)
      field[i] = (axis == 0 ? cell.outLeftR : field[i]) + cell.inLeftR + cell.inRightR
      field[i + 1] = (axis == 0 ? cell.outLeftG : field[i + 1]) + cell.inLeftG + cell.inRightG
      field[i + 2] = (axis == 0 ? cell.outLeftB : field[i + 2]) + cell.inLeftB + cell.inRightB
    }
  }
}

// Keep the previous texture until both sectors have contributed. Each
// native tick processes at most three levels to bound interpreter fuel.
export function stepSolve(): bool {
  if (axis >= 2) return true
  if (pass == 0) seedAxis()
  const end = isDefined(SPARK_NATIVE) ? min(pass + 3, PASSES) : PASSES
  while (pass < end) {
    // The root has no outside illumination. Only its reverse pass is needed.
    if (pass < LEVELS - 1) mergeLevel(2 << pass, false)
    else mergeLevel(2 << (PASSES - pass - 1), true)
    pass++
  }
  if (pass < PASSES) return false
  collectAxis()
  pass = 0
  return ++axis == 2
}
