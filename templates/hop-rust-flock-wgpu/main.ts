import { window, size as windowSize, signal } from "electrobun"
import { Frame } from "electrobun/thunder"

const batch = new Frame()

export function start(): void {
  window("Flocking")
  windowSize(800, 540)
  setup()
}

let seed: u32 = 1327
function random(): f32 {
  seed ^= seed << 13
  seed ^= seed >> 17
  seed ^= seed << 5
  return f32(seed >> 8) / 16777216
}

const limit = 160
const x = new Float32Array(limit), y = new Float32Array(limit)
const u = new Float32Array(limit), v = new Float32Array(limit)
let n = 0
let targetX: f32 = 0, targetY: f32 = 0, time: f32 = 0

function setup(): void { reset() }
export function reset(): void {
  n = 0
  more()
  more()
  more()
}
export function more(): void {
  const end = min(n+24, limit)
  while (n < end) {
    x[n] = random()*1.7-.85
    y[n] = random()*1.7-.85
    u[n] = random()-.5
    v[n] = random()-.5
    n++
  }
}
export function scatter(): void {
  for (let i = 0; i < n; i++) {
    u[i] = random()*2-1
    v[i] = random()*2-1
  }
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  time += dt
  if (pressed) {
    targetX = Mathf.min(.9, Mathf.max(-.9, targetX + dx*.004))
    targetY = Mathf.min(.9, Mathf.max(-.9, targetY - dy*.004))
  } else {
    targetX = .68*Mathf.sin(time*.67)
    targetY = .57*Mathf.cos(time*.95)
  }
  for (let i = 0; i < n; i++) {
    let ax: f32 = 0, ay: f32 = 0, neighbors: f32 = 0
    for (let j = 0; j < n; j++) {
      if (i == j) continue
      const a = x[j]-x[i], b = y[j]-y[i]
      const d = a*a + b*b
      if (d > .09) continue
      // Separation, cohesion and alignment.
      const pull: f32 = 3 - .09 / (d+.0003)
      ax += a*pull + (u[j]-u[i])*2
      ay += b*pull + (v[j]-v[i])*2
      neighbors++
    }
    u[i] += dt * (ax / Mathf.max(neighbors, 1) + (targetX-x[i])*.8)
    v[i] += dt * (ay / Mathf.max(neighbors, 1) + (targetY-y[i])*.8)
    const speed = Mathf.max(.01, Mathf.sqrt(u[i]*u[i] + v[i]*v[i]))
    const a = u[i]/speed, b = v[i]/speed
    u[i] = a*Mathf.min(.6, Mathf.max(.18, speed))
    v[i] = b*Mathf.min(.6, Mathf.max(.18, speed))
    x[i] += u[i]*dt
    y[i] += v[i]*dt
    if (Mathf.abs(x[i]) > .95) u[i] = x[i] > 0 ? -.24 : .24
    if (Mathf.abs(y[i]) > .95) v[i] = y[i] > 0 ? -.24 : .24
    const color: u32 = i%4 ? 0x8cdedc : 0xd7abff
    batch.vertex(x[i]+.035*a/aspect,y[i]+.035*b,.5,1,color)
    batch.vertex(x[i]+(-.02*a-.014*b)/aspect,y[i]-.02*b+.014*a,.5,1,0x6354c8)
    batch.vertex(x[i]+(-.02*a+.014*b)/aspect,y[i]-.02*b-.014*a,.5,1,color)
  }
  batch.present()
}
