// Compiled by the release devkit, then loaded by both hop and hop-ui.
// The harness supplies a per-runner expectation and the translated shader.
import { quit, setTimeout, window } from "electrobun"
import { RayScene, RayBatch } from "electrobun/thunder"
import { shader, expected, portable } from "./ray-fixture"

export function start(): void {
  window("Thunder ray capability")
  setTimeout("check", 100)
}

export function check(): void {
  if (RayScene.supported() != expected || (RayScene.backend() != 0) != expected) unreachable()
  const points = new Float32Array(9)
  points[3] = points[7] = 1
  const indices = new Uint32Array(3)
  indices[1] = 1
  indices[2] = 2
  if (RayBatch.supported() != portable) unreachable()
  if (portable) {
    const b = RayBatch.create(points,indices)
    if (!b) { unreachable(); return }
    if (!b.backend()) unreachable()
    const transform = new Float32Array(12)
    transform[0] = transform[4] = transform[8] = 1
    transform[11] = 2
    const rays = new Float32Array(16)
    rays[0] = rays[1] = 0.25
    rays[8] = -1
    rays[6] = rays[14] = 1
    rays[7] = rays[15] = 100
    if (!b.instances(transform) || !b.trace(rays)) unreachable()
    if (rays[0]!=1 || rays[1]!=2 || rays[4]!=0.25 || rays[5]!=0.25 || rays[8]!=0) unreachable()
    b.dispose()
    if (b.trace(rays) || b.backend()) unreachable()
  }
  const s = RayScene.create(points, indices, shader)
  if (s == null) {
    if (expected) unreachable()
    quit()
    return
  }
  if (!expected) unreachable()
  const matrix = new Float32Array(12)
  matrix[0] = matrix[4] = matrix[8] = 1
  const io = new Float32Array(32)
  for (let i = 0; i < 2; i++) {
    matrix[11] = 2.0 + f32(i)
    io[0] = io[1] = 0.25
    io[2] = 0
    io[8] = -1 // second ray misses
    if (!s.instances(matrix) || !s.write(io.buffer) || !s.dispatch(2) || !s.read(io.buffer)) unreachable()
    if (io[0] != 1 || io[1] != matrix[11] || io[4] != 0.25 || io[5] != 0.25 || io[8] != 0) unreachable()
  }
  s.dispose()
  if (s.dispatch(1)) unreachable()
  quit()
}
