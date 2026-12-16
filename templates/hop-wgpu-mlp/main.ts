const W = 660, H = 320
import { window, size, text } from "electrobun"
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

// Two isolated 320px pads share a single GPU surface.
const bg:u32 = 0xff191510
const ink:u32 = 0xfff5f4ef
const sums = new Float32Array(10*1024)
const input = new Float32Array(1024)
const counts = new Int32Array(10)
let label = -1, pad = -1, lastX = 0, lastY = 0
let held = false, dirty = true

export function start(): void {
  window("Neural Classifier")
  size(1040,780)
  setupQuad()
  clear()
  // Seed the same seven-segment digit templates as the desktop example.
  const masks:i32[] = [119,36,93,109,46,107,123,37,127,111]
  for (let d = 0; d < 10; d++) {
    for (let y = 5; y <= 26; y++) for (let x = 5; x <= 26; x++) {
      const segment = y == 5 ? 0 : y == 16 ? 3 : y == 26 ? 6 :
        x == 5 ? (y < 16 ? 1 : 4) : x == 26 ? (y < 16 ? 2 : 5) : -1
      if (segment >= 0 && (masks[d] & (1 << segment))) sums[d*1024+y*32+x] = 1
    }
  }
}

function erase(offset:i32): void {
  for (let j = 0; j < H; j++) words.fill(bg,j*W+offset,j*W+offset+320)
  dirty = true
}
export function clear(): void {
  words.fill(0xff120d0b)
  erase(0)
  clearTest()
  text("status","Draw a sample and choose its digit")
}
export function clearTest(): void { erase(340); text("guess","–") }
function select(n:i32):void {
  label = n
  text("status","Training digit " + n.toString())
}
export function digit0():void { select(0) }
export function digit1():void { select(1) }
export function digit2():void { select(2) }
export function digit3():void { select(3) }
export function digit4():void { select(4) }
export function digit5():void { select(5) }
export function digit6():void { select(6) }
export function digit7():void { select(7) }
export function digit8():void { select(8) }
export function digit9():void { select(9) }

// Downsample to 32×32 and compare normalized dot products.
function sample(offset:i32): f32 {
  input.fill(0)
  for (let y = 0; y < H; y++) for (let x = 0; x < 320; x++)
    if (words[y*W+offset+x] == ink) input[(y/10)*32+x/10] += .01
  let norm:f32 = 0
  for (let i = 0; i < 1024; i++) norm += input[i]*input[i]
  return Mathf.sqrt(norm)
}
function classify():void {
  const energy = sample(340)
  if (!energy) return
  let best:f32 = -1, digit = 0
  for (let d = 0; d < 10; d++) {
    let sum:f32 = 0, norm:f32 = 0
    for (let i = 0; i < 1024; i++) {
      const v = sums[d*1024+i]
      sum += input[i]*v
      norm += v*v
    }
    const score = sum/(energy*Mathf.sqrt(norm))
    if (score > best) { best = score; digit = d }
  }
  text("guess", digit.toString())
}
export function save():void {
  if (label < 0) { text("status","Choose a digit"); return }
  if (!sample(0)) { text("status","Draw a sample first"); return }
  for (let i = 0; i < 1024; i++) sums[label*1024+i] += input[i]
  counts[label]++
  text("status","Saved " + label.toString() + " · " + counts[label].toString() + " samples")
  erase(0)
  classify()
}
function stamp(x:i32,y:i32):void {
  for (let j = max(0,y-10); j <= min(319,y+10); j++)
    for (let i = max(0,x-10); i <= min(319,x+10); i++)
      if ((i-x)*(i-x)+(j-y)*(j-y) <= 100) words[j*W+pad+i] = ink
  dirty = true
}
export function frame(dt:f32, aspect:f32, dx:f32, dy:f32, pressed:i32):void {
  const px = i32((pointerX()+1)*330), y = i32((f32(1)-pointerY())*160)
  if (pressed && !held) {
    pad = px < 320 ? 0 : px >= 340 ? 340 : -1
    lastX = px-pad
    lastY = y
  }
  const x = px-pad
  if (pressed && pad >= 0 && x >= 0 && x < 320 && y >= 0 && y < 320) {
    const steps = max(1,max(abs(x-lastX),abs(y-lastY))/3)
    if (!held || x != lastX || y != lastY) for (let i = 0; i <= steps; i++)
      stamp(lastX+(x-lastX)*i/steps,lastY+(y-lastY)*i/steps)
    lastX = x; lastY = y
  }
  if (held && !pressed && pad == 340) classify()
  held = pressed != 0
  present(dirty)
  dirty = false
}
