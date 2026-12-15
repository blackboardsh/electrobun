import { window, size as windowSize, text } from "electrobun"
import { Frame, pointerX, pointerY } from "electrobun/thunder"

const batch = new Frame()

export function start(): void {
  window("Particles")
  windowSize(1080, 740)
  text("pattern", "Burst")
}

function line(x: f32, y: f32, a: f32, b: f32, width: f32, color: u32): void {
  const k = width / Mathf.max(0.001, Mathf.sqrt((a-x)*(a-x) + (b-y)*(b-y)))
  const u = (y-b)*k, v = (a-x)*k
  batch.vertex(x+u, y+v, .4, 1, color)
  batch.vertex(x-u, y-v, .4, 1, color)
  batch.vertex(a+u, b+v, .4, 1, color)
  batch.vertex(x-u, y-v, .4, 1, color)
  batch.vertex(a-u, b-v, .4, 1, color)
  batch.vertex(a+u, b+v, .4, 1, color)
}

let seed: u32 = 1327
function random(): f32 {
  seed ^= seed << 13
  seed ^= seed >> 17
  seed ^= seed << 5
  return f32(seed >> 8) / 16777216
}

const N = 860
const x = new Float32Array(N), y = new Float32Array(N)
const u = new Float32Array(N), v = new Float32Array(N), life = new Float32Array(N)
let tx: f32 = 0, ty: f32 = 0, g: f32 = .55, angle: f32 = 0
let warm = false, mode = 0

export function pattern(): void {
  mode = (mode + 1) % 3
  text("pattern", mode == 0 ? "Burst" : mode == 1 ? "Fountain" : "Spiral")
  burst()
}

function emit(i: i32): void {
  const a = mode == 0 ? random() * 6.283 + angle : mode == 1 ? 1.27 + random()*.6 : angle*6 + f32(i%4)*1.5708 + random()*.16
  const speed: f32 = .2 + random() * .75
  x[i] = tx
  y[i] = ty
  u[i] = Mathf.cos(a)*speed
  v[i] = Mathf.sin(a)*speed+.32
  life[i] = .1 + random() * 1.35
}

export function gravity(): void { g = g > 0 ? -.55 : .55 }
export function palette(): void { warm = !warm }
export function burst(): void { life.fill(0) }

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  angle += dt
  if (pressed) {
    tx = Mathf.min(.9, Mathf.max(-.9, pointerX()))
    ty = Mathf.min(.9, Mathf.max(-.9, pointerY()))
  }
  for (let i = 0; i < N; i++) {
    life[i] -= dt
    if (life[i] <= 0) emit(i)
    v[i] -= g * dt
    const px = x[i], py = y[i]
    x[i] += u[i] * dt / aspect
    y[i] += v[i] * dt
    const c: u32 = warm ? (i%2 ? 0xffde70 : 0xff7c89) : (i%2 ? 0x78fbdc : 0x9687ff)
    line(px,py,x[i],y[i],.001 + life[i]*.004,c)
  }
  batch.present()
}
