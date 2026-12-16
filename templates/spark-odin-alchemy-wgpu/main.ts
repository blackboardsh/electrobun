const W = 160, H = 90
import { window, size as windowSize, text } from "electrobun"
import { IndexedGeometry, Texture, RenderPass, pointerX, pointerY } from "electrobun/thunder"

// One retained quad. Only the RGBA texture changes with the simulation.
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
    const u = f32(i % 2), v = f32(i / 2)
    positions[p] = 2 * u - 1
    positions[p + 1] = 1 - 2 * v
    positions[p + 2] = .5
    positions[p + 3] = positions[p + 4] = positions[p + 5] = positions[p + 8] = 1
    positions[p + 9] = u
    positions[p + 10] = v
    mvp[i * 5] = 1
  }
  indices[0] = 0; indices[1] = 2; indices[2] = 1
  indices[3] = 1; indices[4] = 2; indices[5] = 3
}

const words = Uint32Array.wrap(pixels.buffer)

function present(changed: bool): void {
  if (changed) texture.dispose()
  pass.draw(quad, mvp, 0xffffffff, true, null, null, texture)
  pass.present()
}

const AIR: u8 = 0, SAND: u8 = 1, WATER: u8 = 2, FIRE: u8 = 3, STONE: u8 = 4
const SEED: u8 = 5, PLANT: u8 = 6, OIL: u8 = 7
// Packed RGBA pixels on little endian Wasm.
const colors: StaticArray<u32> = [0xff2c1817, 0xff73c4f6, 0xffda9d47, 0xff4065ff, 0xff9e7481, 0xff81e5c2, 0xff8bcc5c, 0xff4979a8]
const grid = new Uint8Array(W * H)
const moved = new Uint8Array(W * H)
let tick: f32 = 0, state: u32 = 1327, brush = 5
let material = SAND, paused = false, dirty = true

function random(): u32 {
  state ^= state << 13
  state ^= state >> 17
  state ^= state << 5
  return state
}

export function start(): void {
  window("Alchemy")
  windowSize(1160, 760)
  setupQuad()
  reset()
}
export function sand(): void { material = SAND; text("tool", "Sand") }
export function water(): void { material = WATER; text("tool", "Water") }
export function fire(): void { material = FIRE; text("tool", "Fire") }
export function wall(): void { material = STONE; text("tool", "Stone") }
export function seed(): void { material = SEED; text("tool", "Seeds") }
export function oil(): void { material = OIL; text("tool", "Oil") }
export function erase(): void { material = AIR; text("tool", "Erase") }
export function radius(): void {
  brush = brush == 5 ? 10 : brush == 10 ? 2 : 5
  text("radius", brush.toString())
}
export function pause(): void {
  paused = !paused
  text("pause", paused ? "Resume" : "Pause")
}
export function step(): void {
  if (!paused) pause()
  simulate()
}
export function reset(): void {
  tick = 0
  state = 1327
  dirty = true
  grid.fill(AIR)
  sand()
  brush = 2
  radius()
  if (paused) pause()
  text("pause", "Pause")
  for (let i = 0; i < W; i++) {
    grid[i] = grid[W*(H-1)+i] = STONE
    if (i > 7 && i < 60) grid[47*W+i] = STONE
    if (i > 92 && i < 143) grid[61*W+i] = STONE
  }
  for (let j = 0; j < H; j++) {
    grid[j*W] = grid[(j+1)*W-1] = STONE
    if (j > 40 && j < 61) grid[j*W+92] = grid[j*W+142] = STONE
  }
  for (let y = 0; y < 24; y++) {
    for (let x = 0; x < 47; x++) {
      grid[(9+y)*W+17+x] = SAND
      grid[(37+y)*W+93+x] = y > 7 ? WATER : OIL
    }
  }
  for (let x = 0; x < W; x++) {
    for (let y = H-8; y < H-1; y++) if (x > 0 && x < W-1) grid[y*W+x] = WATER
    if (x % 14 == 7) grid[(H-11)*W+x] = SEED
  }
}

// Displaced liquids trade places with heavier neighbors.
function move(i: i32, j: i32): bool {
  const from = grid[i], to = grid[j]
  if (to != AIR && !((from == SAND || from == SEED) && (to == WATER || to == OIL))
      && !(from == WATER && to == OIL && j > i + 1)) return false
  grid[i] = to
  grid[j] = from
  moved[j] = 1
  return true
}

function simulate(): void {
  dirty = true
  moved.fill(0)
  for (let row = H-2; row > 0; row--) {
    const reverse = random() & 1
    for (let k = 1; k < W-1; k++) {
      const i = row*W + (reverse ? W-1-k : k)
      const kind = grid[i]
      if (!kind || kind == STONE || moved[i]) continue
      const d = random() & 1 ? 1 : -1
      if (kind == FIRE) {
        if (grid[i+W] == WATER || grid[i+d] == WATER || random() % 25 == 0) grid[i] = AIR
        else {
          const j = random() & 1 ? i+d : i+W
          if (grid[j] == OIL || grid[j] == PLANT) grid[j] = FIRE
          if (!move(i,i-W)) move(i,i-W+d)
        }
      } else if (kind == PLANT || (kind == SEED && (grid[i+W] == WATER || grid[i+d] == WATER))) {
        grid[i] = PLANT
        if (row > 1 && random() % 12 == 0 && grid[i-W+d] == WATER) grid[i-W+d] = PLANT
      } else {
        if (move(i,i+W) || move(i,i+W+d) || move(i,i+W-d)) continue
        if ((kind == WATER || kind == OIL) && !move(i,i+d)) move(i,i-d)
      }
    }
  }
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  if (pressed) {
    const x = i32((f32(1)+pointerX()) * (f32(W)/2)), y = i32((f32(1)-pointerY()) * (f32(H)/2))
    for (let j = -brush; j <= brush; j++) for (let k = -brush; k <= brush; k++) {
      if (x+k <= 0 || x+k >= W-1 || y+j <= 0 || y+j >= H-1 || k*k+j*j > brush*brush) continue
      grid[(y+j)*W+x+k] = material
    }
    dirty = true
  }
  if (!paused) {
    tick += Mathf.min(dt,.05)
    if (tick >= .025) { simulate(); tick = 0 }
  }
  if (dirty) for (let i = 0; i < W*H; i++) unchecked(words[i] = colors[grid[i]])
  present(dirty)
  dirty = false
}
