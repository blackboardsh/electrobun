import { window, size as windowSize, signal } from "electrobun"
import { Frame } from "electrobun/thunder"

const batch = new Frame()

export function start(): void {
  window("Triangle")
  windowSize(640, 640)
}

let angle: f32 = 0
let speed: f32 = .6
let playing = true

export function flip(): void { speed = -speed }
export function freeze(): void { playing = !playing }

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  angle += pressed ? dx * .012 : playing ? dt * speed : 0
  const radius: f32 = .8 * Mathf.min(1, aspect)
  for (let i = 0; i < 3; i++) {
    const a = angle + Mathf.PI * 2 * f32(i) / 3
    const color: u32 = i == 0 ? 0x39e4c6 : i == 1 ? 0xa28eff : 0xff9664
    batch.vertex(Mathf.sin(a) * radius / aspect, Mathf.cos(a) * radius, .5, 1, color)
  }
  batch.present()
}
