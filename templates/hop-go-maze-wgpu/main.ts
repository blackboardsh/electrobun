import { window, size as windowSize, signal } from "electrobun"
import { Frame } from "electrobun/thunder"

const batch = new Frame()

export function start(): void {
  window("Maze Solver")
  windowSize(1120, 740)
  setup()
}

function rect(x: f32, y: f32, w: f32, h: f32, color: u32, z: f32 = 0.5): void {
  batch.vertex(x, y, z, 1, color)
  batch.vertex(x+w, y, z, 1, color)
  batch.vertex(x+w, y+h, z, 1, color)
  batch.vertex(x, y, z, 1, color)
  batch.vertex(x+w, y+h, z, 1, color)
  batch.vertex(x, y+h, z, 1, color)
}

let seed: u32 = 1327
function random(): f32 {
  seed ^= seed << 13
  seed ^= seed >> 17
  seed ^= seed << 5
  return f32(seed >> 8) / 16777216
}

const W = 43, H = 25, N = W*H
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
  for (let k = 0; k < 3 && head < tail && !solved; k++) step()
  const h = Mathf.min(2/<f32>H, 2*aspect/<f32>W), w = h/aspect
  for (let i = 0; i < N; i++) {
    const c: u32 = i == finishCell ? 0xff956a : i == startCell ? 0xffffff :
      open[i] == 3 ? 0x58f3c4 : open[i] == 2 ? 0x7360d1 : open[i] == 1 ? 0x372e60 : 0x141425
    rect((f32(i%W)-f32(W)*.5)*w, (f32(H)*.5-1-f32(i/W))*h, w,h,c)
  }
  batch.present()
}
