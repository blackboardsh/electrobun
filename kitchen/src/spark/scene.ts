import { Scene, PerspectiveCamera, Renderer, MeshBasicMaterial, Mesh, BoxGeometry } from "electrobun/thumper"

const scene = new Scene()
const camera = new PerspectiveCamera(36, 1, 0.1, 100)
const renderer = new Renderer()
const cubes = new Array<Mesh>()

export function setup(): void {
  scene.background = 0x172738
  const palette: i32[] = [0x7befd0, 0x36bcad, 0xffbf73, 0xff8956, 0xc2b4ff, 0x8f79dc]
  for (let i = 0; i < 3; i++) {
    const material = new MeshBasicMaterial()
    for (let j = 0; j < 6; j++) material.faceColors.push(palette[(i * 2 + j) % 6])
    const cube = new Mesh(new BoxGeometry(1.75, 0.32, 1.75), material)
    cube.position.y = (1 - f32(i)) * 0.49
    cubes.push(cube)
    scene.add(cube)
  }
}
let angle: f32 = 0.42
let tilt: f32 = 0.33

export function draw(dt: f32, aspect: f32, dx: f32, dy: f32, paused: bool): void {
  camera.aspect = aspect
  camera.position.z = 0.8 + 4.7 / Mathf.min(1, aspect)
  angle += dx * 0.015 + (paused ? 0 : dt * 0.45)
  tilt = Mathf.min(0.75, Mathf.max(-0.75, tilt + dy * 0.01))
  for (let i = 0; i < 3; i++) {
    const y: f32 = (1 - f32(i)) * 0.49
    cubes[i].position.set(0, Mathf.cos(tilt) * y, Mathf.sin(tilt) * y)
    cubes[i].rotation.set(tilt, angle + f32(i) * 0.12, 0)
  }
  renderer.render(scene, camera)
}
