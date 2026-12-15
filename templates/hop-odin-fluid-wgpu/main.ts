import { window, signal } from "electrobun"
import { Frame, pointerX, pointerY } from "electrobun/thunder"

const batch = new Frame()

export function start(): void {
  window("Neon Fluid")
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

const W = 80, H = 48, N = W*H
const u = new Float32Array(N), v = new Float32Array(N), dye = new Float32Array(N)
const pu = new Float32Array(N), pv = new Float32Array(N), pd = new Float32Array(N)
const pressure = new Float32Array(N), divergence = new Float32Array(N)
let x: f32 = f32(W)/2, y: f32 = f32(H)/2, warm = false
function setup(): void { swirl() }
export function clear(): void { u.fill(0); v.fill(0); dye.fill(0); pressure.fill(0) }
export function palette(): void { warm = !warm }
export function swirl(): void {
  for (let i = 0; i < N; i++) {
    const a = f32(i%W)-x, b = f32(i/W)-y
    const s = Mathf.exp(-(a*a+b*b)/260)
    u[i] -= b*s*4
    v[i] += a*s*4
    dye[i] += s*(1 + Mathf.sin(a*.6))
  }
}

function sample(f: Float32Array, a: f32, b: f32): f32 {
  const i = i32(a)+W*i32(b), s = a-f32(i32(a)), t = b-f32(i32(b))
  return (f[i]*(1-s)+f[i+1]*s)*(1-t) + (f[i+W]*(1-s)+f[i+W+1]*s)*t
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  dt = Mathf.min(.06,dt)
  x = Mathf.max(2,Mathf.min(f32(W)-3,(f32(1)+pointerX())*(f32(W)/2)))
  y = Mathf.max(2,Mathf.min(f32(H)-3,(f32(1)+pointerY())*(f32(H)/2)))
  if (pressed) {
    const i = i32(x)+i32(y)*W
    for (let r = -1; r <= 1; r++) for (let k = -1; k <= 1; k++) {
      const j = i+r*W+k
      u[j] = dx*3
      v[j] = -dy*3
      dye[j] = 2
    }
  }
  // Semi-Lagrangian advection followed by pressure projection.
  for (let i = W; i < N-W; i++) {
    const a = Mathf.max(0,Mathf.min(f32(W)-1.01,f32(i%W)-u[i]*dt))
    const b = Mathf.max(0,Mathf.min(f32(H)-1.01,f32(i/W)-v[i]*dt))
    pu[i] = sample(u,a,b)*.995
    pv[i] = sample(v,a,b)*.995
    pd[i] = sample(dye,a,b)*.999
  }
  for (let i = W+1; i < N-W-1; i++)
    divergence[i] = .5*(pu[i+1]-pu[i-1]+pv[i+W]-pv[i-W])
  for (let k = 0; k < 6; k++) {
    for (let i = W+1; i < N-W-1; i++) {
      if (i%W == 0 || i%W == W-1) continue
      pressure[i] = (pressure[i-1]+pressure[i+1]+pressure[i-W]+pressure[i+W]-divergence[i])*.25
    }
  }
  const w: f32 = 2.0/f32(W), h: f32 = 2.0/f32(H)
  for (let i = W+1; i < N-W-1; i++) {
    if (i%W == 0 || i%W == W-1) continue
    u[i] = pu[i]-(pressure[i+1]-pressure[i-1])*.5
    v[i] = pv[i]-(pressure[i+W]-pressure[i-W])*.5
    dye[i] = pd[i]
    const s = Mathf.min(1,pd[i])
    if (s < .01) continue
    const a = u32(Mathf.sqrt(s)*198), b = u32(s*s*172)
    rect(f32(i%W)*w-1, f32(i/W)*h-1,w,h,
      warm ? 0x25132c + (a<<16) + (b<<8) : 0x162035 + (b<<8) + a)
  }
  batch.present()
}
