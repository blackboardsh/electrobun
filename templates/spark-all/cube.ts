import * as THREE from "electrobun/thumper"

const scene = new THREE.Scene()
const camera = new THREE.PerspectiveCamera(45, 1, 0.1, 100)
const renderer = new THREE.Renderer()
const material = new THREE.MeshBasicMaterial()
const cube = new THREE.Mesh(new THREE.BoxGeometry(1, 1, 1), material)
let velocity: f32 = 0.48

export function setup(): void {
  scene.background = 0x251e45
  material.faceColors = [0x8871ff, 0xac8aff, 0x37cdb9, 0x52ebcd, 0xff966c, 0xffca7e]
  cube.rotation.set(0.48, 0.65, 0)
  scene.add(cube)
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  camera.aspect = aspect
  camera.position.z = 0.8 + 2.05 / Mathf.min(1, aspect)
  cube.rotation.x += dy * 0.015
  cube.rotation.y += dx * 0.015
  if (dx != 0) velocity = Mathf.max(-6, Mathf.min(6, dx * 0.015 / Mathf.max(dt, 0.008)))
  if (!pressed) {
    cube.rotation.y += velocity * dt
    velocity += (0.48 - velocity) * (1 - Mathf.exp(-2 * dt))
  }
  renderer.render(scene, camera)
}
