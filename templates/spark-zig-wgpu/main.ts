import { window, size as windowSize, signal } from "electrobun"
const W = 1024, H = 640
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
  window("Mandelbrot")
  windowSize(1040, 720)
  setupQuad()
  setup()
}

let centerX: f32 = -.7, centerY: f32 = 0, scale: f32 = 2.75
let count = 0
function setup(): void { signal("count", count) }
export function palette(): void { count++; setup() }
export function zoom(): void { scale = Mathf.max(.00012,scale*.65) }
export function reset(): void { scale = 2.75; centerX = -.7; centerY = 0; count = 0; setup() }

function color(cx: f32, cy: f32): u32 {
  const y2 = cy*cy, x = cx - f32(.25), q = x*x+y2
  if (q*(q+x) < .25*y2 || (cx+1)*(cx+1)+y2 < .0625) return 0x15152b
  let a: f32 = 0, b: f32 = 0
  for (let k = 0; k < 60; k++) {
    const u = a*a, v = b*b
    if (u+v > 4) {
      const phase = f32(k)*.31 + f32(count)
      return u32(f32(124)+f32(110)*Mathf.cos(phase+2))<<16 |
        u32(f32(124)+f32(110)*Mathf.cos(phase+1))<<8 | u32(f32(124)+f32(110)*Mathf.cos(phase))
    }
    b = 2*a*b + cy
    a = u-v+cx
  }
  return 0x15152b
}

let lastX:f32 = 0, lastY:f32 = 0, lastAspect:f32 = 0, lastScale:f32 = 0
let lastPalette = -1, row = H

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  centerX -= dx*.0016*scale
  centerY += dy*.0016*scale
  // Draw a fast preview on motion, then refine in strips without blocking input.
  const preview = lastX != centerX || lastY != centerY || lastScale != scale ||
    lastAspect != aspect || lastPalette != count
  if (!preview && row == H) { present(false); return }
  lastX = centerX; lastY = centerY; lastScale = scale; lastAspect = aspect; lastPalette = count
  const stride = preview ? 4 : 1
  const end = preview ? H : min(H, row+64)
  for (let j = preview ? 0 : row; j < end; j += stride) {
    const y = centerY + (.5 - (f32(j)+.5)/f32(H))*scale
    for (let i = 0; i < W; i += stride) {
      const c = color(centerX + ((f32(i)+.5)/f32(W)-.5)*scale*aspect,y)
      const rgba = 0xff000000 | (c>>16) | (c&0xff00) | (c<<16)
      for (let k = 0; k < stride; k++) words[j*W+i+k] = rgba
    }
    for (let k = 1; k < stride; k++) memory.copy(words.dataStart + (j+k)*W*4, words.dataStart + j*W*4,W*4)
  }
  row = preview ? 0 : end
  present(true)
}
