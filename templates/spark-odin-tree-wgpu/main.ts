import { window, size as windowSize, signal } from "electrobun"
import { Frame } from "electrobun/thunder"

const batch = new Frame()

export function start(): void {
  window("Tree Studio")
  windowSize(1120, 740)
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

let growth: f32 = 0, time: f32 = 0, breeze: f32 = .12
let branchAngle: f32 = .48, autumn = false
let aspect: f32 = 1

export function grow(): void { growth = 0 }
export function season(): void { autumn = !autumn }
export function species(): void { branchAngle = branchAngle > .4 ? .32 : .56; grow() }

function branch(x:f32,y:f32,a:f32,length:f32,depth:i32): void {
  const part = Mathf.min(1, growth - f32(depth))
  if (part <= 0) return
  const wind = breeze * Mathf.sin(time*1.7 + x*3 + y) * f32(depth) / 10
  const u = x + length * part * Mathf.sin(a+wind) / aspect
  const v = y + length * part * Mathf.cos(a+wind)
  const color: u32 = depth < 5 ? 0xc88c68 : autumn ? (depth%2 ? 0xfcd566 : 0xff8069) : (depth%2 ? 0x8dedcb : 0x47bf93)
  line(x,y,u,v,depth > 6 ? .009 : .05*length,color)
  if (depth < 9) {
    branch(u,v,a*.85+branchAngle,length*.79,depth+1)
    branch(u,v,a*.89-branchAngle,length*.73,depth+1)
  }
}

export function frame(dt: f32, ratio: f32, dx: f32, dy: f32, pressed: i32): void {
  growth = Mathf.min(10,growth+dt*4)
  aspect = ratio
  time += dt
  breeze = Mathf.max(-.8, Mathf.min(.8, breeze+dx*.003))
  branch(0,-.9,0,.51,0)
  batch.present()
}
