import { unpackLogo } from "./artwork"
import { window, transparent, alwaysOnTop, size, tray } from "electrobun"
import { pointerX, pointerY, Texture, RenderPass, IndexedGeometry } from "electrobun/thunder"

const pixels = unpackLogo()
const logo = new Texture(500, 500, pixels)
const pass = new RenderPass()
const matrix = new Float32Array(16)
const vertices = new Float32Array(44)
const indices = new Uint32Array(6)
const quad = new IndexedGeometry(vertices, indices)

export function start(): void {
  window("Bunny")
  size(160, 160)
  transparent(true)
  alwaysOnTop(true)
  tray("Show Bunny")
  indices[1] = 2; indices[2] = 1; indices[3] = 1; indices[4] = 2; indices[5] = 3
  for (let i = 0; i < 4; i++) {
    const p = 11*i, x = f32(i%2), y = f32(i/2)
    vertices[p] = x*2-1
    vertices[p+1] = 1-y*2
    vertices[p+3] = vertices[p+4] = vertices[p+5] = vertices[p+8] = 1
    vertices[p+9] = x
    vertices[p+10] = y
  }
}

let yaw: f32 = 0, pitch: f32 = 0, vx: f32 = 0, vy: f32 = 0, elapsed: f32 = 0
function angle(n: f32): f32 {
  return Mathf.min(1, Mathf.max(-1, n)) * (32 * Mathf.PI / 180)
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, down: i32): void {
  // Fixed 60 Hz spring to match the original CSS perspective animation.
  elapsed += Mathf.min(dt, .05)
  while (elapsed >= 1.0/60) {
    elapsed -= 1.0/60
    vx = (vx + (angle(pointerX()) - yaw)*.08)*.85
    vy = (vy + (-angle(pointerY()) - pitch)*.08)*.85
    yaw += vx
    pitch += vy
  }
  const cx = Mathf.cos(pitch), sx = Mathf.sin(pitch)
  const cy = Mathf.cos(yaw), sy = Mathf.sin(yaw)
  matrix[0] = cy/aspect
  matrix[1] = sx*sy
  matrix[3] = .22*cx*sy
  matrix[5] = cx
  matrix[7] = -.22*sx
  matrix[14] = .5
  matrix[15] = 1
  pass.draw(quad, matrix, 0xffffff, true, null, null, logo, 1, true)
  pass.present()
}
