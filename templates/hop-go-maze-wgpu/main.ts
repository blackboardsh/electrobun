import { window, size as windowSize, signal } from "electrobun"
const W = 125, H = 77, N = W*H
import { IndexedGeometry, Texture, RenderPass } from "electrobun/thunder"

// One retained quad. Only the RGBA texture changes when the scene changes.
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

export function start(): void {
  window("Maze Solver")
  windowSize(1120, 740)
  setupQuad()
  setup()
}

let seed: u32 = 1327
function random(): f32 {
  seed ^= seed << 13
  seed ^= seed >> 17
  seed ^= seed << 5
  return f32(seed >> 8) / 16777216
}


const startCell = W+1, finishCell = N-W-2
const offsets: i32[] = [1, W, -1, -W]
const open = new Uint8Array(N)
const queue = new Int32Array(N)
const parent = new Int32Array(N)
let cut = 0, head = 0, tail = 0
let solved = false
function setup(): void { generate() }

export function shortcuts(): void {
  cut = (cut + 4) % 16
  generate()
}

export function generate(): void {
  open.fill(0)
  let top = 0
  queue[0] = startCell
  open[startCell] = 1
  // Iterative depth-first carving visits each odd cell exactly once.
  while (top >= 0) {
    const i = queue[top--]
    const first = i32(random()*4)
    for (let d = 0; d < 4; d++) {
      const step = offsets[(first + d) % 4]
      const j = i + step*2
      if ((step == 1 && i%W >= W-2) || (step == -1 && i%W <= 1)) continue
      if (j < W || j >= N-W || open[j]) continue
      open[i+step] = open[j] = 1
      queue[++top] = i
      queue[++top] = j
      break
    }
  }
  for (let i = W+1; i < N-W-1; i++) {
    if (i%W > 0 && i%W < W-1 && random()*100 < f32(cut)) open[i] = 1
  }
  solve()
}

export function solve(): void {
  for (let i = 0; i < N; i++) if (open[i]) open[i] = 1
  parent.fill(-1)
  parent[startCell] = startCell
  queue[0] = startCell
  head = 0
  tail = 1
  solved = false
}

function step(): void {
  const i = queue[head++]
  open[i] = 2
  if (i == finishCell) {
    solved = true
    for (let j = i; j != startCell; j = parent[j]) open[j] = 3
    return
  }
  for (let d = 0; d < 4; d++) {
    const j = i + offsets[d]
    if (!open[j] || parent[j] >= 0) continue
    parent[j] = i
    queue[tail++] = j
  }
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  const changed = !solved && head < tail
  for (let k = 0; k < 22 && head < tail && !solved; k++) step()
  const ratio: f32 = f32(W)/f32(H)
  mvp[0] = Mathf.min(1, ratio/aspect)
  mvp[5] = Mathf.min(1, aspect/ratio)
  if (changed) for (let i = 0; i < N; i++) {
    words[i] = i == finishCell ? 0xff6a95ff : i == startCell ? 0xffffffff :
      open[i] == 3 ? 0xffc4f358 : open[i] == 2 ? 0xffd16073 : open[i] == 1 ? 0xff602e37 : 0xff251414
  }
  present(changed)
}
