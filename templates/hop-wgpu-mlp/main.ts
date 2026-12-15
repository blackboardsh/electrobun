import { window, size as windowSize, signal } from "electrobun"
import { Frame } from "electrobun/thunder"

const batch = new Frame()

export function start(): void {
  window("Neural Classifier")
  windowSize(1040, 780)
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

const N = 96, hidden = 10
const x = new Float32Array(N), y = new Float32Array(N), labels = new Float32Array(N)
const u = new Float32Array(hidden), v = new Float32Array(hidden), bias = new Float32Array(hidden)
const activations = new Float32Array(hidden), output = new Float32Array(hidden)
let offset: f32 = 0, running = true

function setup(): void { data() }
export function data(): void {
  for (let i = 0; i < N; i++) {
    labels[i] = f32(i%2)
    const r: f32 = .2 + labels[i]*.5 + random()*.18
    const a = random()*6.283
    x[i] = r*Mathf.cos(a)
    y[i] = r*Mathf.sin(a)
  }
  reset()
}
export function reset(): void {
  offset = 0
  for (let i = 0; i < hidden; i++) {
    u[i] = random()*4-2
    v[i] = random()*4-2
    bias[i] = random()*2-1
    output[i] = random()-.5
  }
}
export function train(): void { running = !running }

function predict(a: f32, b: f32): f32 {
  let z = offset
  for (let i = 0; i < hidden; i++) {
    activations[i] = Mathf.tanh(u[i]*a + v[i]*b + bias[i])
    z += output[i]*activations[i]
  }
  return 1/(1+Mathf.exp(-z))
}

function learn(j: i32): void {
  const delta = (labels[j]-predict(x[j],y[j]))*.065
  offset += delta
  for (let i = 0; i < hidden; i++) {
    const t = activations[i]
    const d = delta*output[i]*(1-t*t)
    output[i] += delta*t
    u[i] += d*x[j]
    v[i] += d*y[j]
    bias[i] += d
  }
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  if (running) for (let i = 0; i < 60; i++) learn(i32(random()*f32(N)))
  const w: f32 = 2.0/60
  for (let i = 0; i < 3600; i++) {
    const a = f32(i%60)*w-1, b = f32(i/60)*w-1
    const p = predict(a,b)
    const c: u32 = 0x241834 + (u32((f32(1)-p)*110)<<16) + (u32(p*100)<<8) + u32(p*70)
    rect(a/aspect,b,w/aspect,w,c)
  }
  for (let i = 0; i < N; i++)
    rect((x[i]-.019)/aspect,y[i]-.019,.038/aspect,.038,labels[i] > 0 ? 0x69ffe4 : 0xffb3ae,.25)
  batch.present()
}
