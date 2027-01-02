// A small scene that exercises both transient and retained draws in each engine.
// The compact smoke runner exits after 120 frames.
import { window, size } from 'electrobun'
import { Frame, RenderPass, IndexedGeometry, Texture, surfaceWidth } from 'electrobun/thunder'

const triangle = new Frame()
const pass = new RenderPass(0x182033)
const matrix = new Float32Array(16)
const mesh = new Float32Array(33)
const indices = new Uint32Array(3)
const pixels = new Uint8Array(4)
let tick = 0

export function start(): void {
  window('Spark scene')
  size(300, 240)
  matrix[0] = matrix[5] = matrix[10] = matrix[15] = 1
  for (let i = 0; i < 3; i++) {
    indices[i] = i
    const j = i * 11
    mesh[j] = i == 0 ? -0.7 : i == 1 ? 0.7 : 0
    mesh[j+1] = i == 2 ? 0.8 : -0.7
    mesh[j+2] = 0.5
    mesh[j+3+i] = 1
    mesh[j+8] = 1
  }
  pixels.fill(255)
}

const geometry = new IndexedGeometry(mesh, indices)
const texture = new Texture(1, 1, pixels)

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, down: i32): void {
  if (!(aspect > 0 && dt >= 0 && surfaceWidth() > 0)) unreachable()
  tick++
  if (tick <= 30) {
    triangle.vertex(-0.7, -0.7, 0.5, 1, 0xff4466)
    triangle.vertex(0.7, -0.7, 0.5, 1, 0x66ff88)
    triangle.vertex(0, 0.8, 0.5, 1, 0x5588ff)
    triangle.present()
  } else {
    matrix[12] = Mathf.sin(f32(tick) / 20) * 0.1
    pass.draw(geometry, matrix, 0xffffff, true, null, null, texture)
    pass.present()
    // Freeing after submission must allow the next frame to upload again.
    if (tick == 60) {
      texture.dispose()
      geometry.dispose()
    }
  }
}
