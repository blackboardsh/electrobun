import { window, size as windowSize, signal } from "electrobun"
import { Frame } from "electrobun/thunder"

const batch = new Frame()

export function start(): void {
  window("Fractal Studio")
  windowSize(900, 560)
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

const W = 112, H = 64
let centerX: f32 = -.7, centerY: f32 = 0, scale: f32 = 2.75
let count = 0
function setup(): void { signal("count", count) }
export function palette(): void { count++; setup() }
export function zoom(): void { scale = Mathf.max(.00012,scale*.65) }
export function reset(): void { scale = 2.75; centerX = -.7; centerY = 0; count = 0; setup() }

function color(cx: f32, cy: f32): u32 {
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

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  centerX -= dx*.0025*scale
  centerY += dy*.0025*scale
  const w: f32 = 2.0/f32(W), h: f32 = 2.0/f32(H)
  for (let i = 0; i < W*H; i++) {
    const x = f32(i%W)*w-1, y = f32(i/W)*h-1
    rect(x,y,w,h,color(centerX+x*scale*aspect*.5, centerY+y*scale*.5))
  }
  batch.present()
}
