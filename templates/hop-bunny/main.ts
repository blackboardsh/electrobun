import { window } from "electrobun"
import * as THREE from "electrobun/thumper"

const scene = new THREE.Scene()
const camera = new THREE.PerspectiveCamera(42, 1, .1, 40)
const renderer = new THREE.ThunderRenderer()
const bunny = new THREE.Group()
const sphere = new THREE.SphereGeometry(1,16,12)
const fur: u32 = 0xfff0ee, pink: u32 = 0xff898b, ink: u32 = 0x442647

function part(x: f32, y:f32, z:f32, w:f32, h:f32, d:f32, color:u32): THREE.Mesh {
  const m = new THREE.Mesh(sphere,new THREE.MeshLambertMaterial(color))
  m.position.set(x,y,z)
  m.scale.set(w,h,d)
  bunny.add(m)
  return m
}

export function start(): void {
  window("Bunny")
  scene.background = 0x252044
  scene.add(new THREE.AmbientLight(0xffe6fc,.53))
  const sun = new THREE.DirectionalLight(0xffefde,.81)
  sun.position.set(4,6,2)
  scene.add(sun)
  scene.add(bunny)
  part(0,-.6,0,.73,.85,.65,fur)
  part(0,.33,.15,.82,.68,.75,fur)
  part(0,.2,.89,.085,.067,.06,pink)
  part(0,-.83,-.69,.25,.25,.23,fur)
  for (let k = -1; k <= 1; k+=2) {
    const s = f32(k)
    part(s*.3,.35,.85,.073,.103,.052,ink)
    part(s*.44,.15,.75,.13,.062,.054,pink)
    part(s*.34,1.39,.12,.23,.73,.21,fur).rotation.z = -s*.18
    part(s*.34,1.40,.245,.14,.59,.11,pink).rotation.z = -s*.18
    part(s*.52,-1.24,.19,.31,.25,.45,fur)
    part(s*.52,-.55,.35,.21,.42,.23,fur).rotation.z = s*.4
  }
}
let spin = true
let speed: f32 = 0, height: f32 = 0
export function hop(): void { speed = 3.7 }
export function toggle(): void { spin = !spin }

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  camera.aspect = aspect
  camera.position.z = 6.5/Mathf.min(aspect,1)
  camera.updateProjectionMatrix()
  bunny.rotation.y += pressed ? dx*.012 : spin ? dt*.5 : 0
  bunny.rotation.x = Mathf.min(1,Mathf.max(-1,bunny.rotation.x+dy*.01))
  speed -= dt*12
  height = Mathf.max(0,height+speed*dt)
  if (height == 0) speed = 0
  bunny.position.y = height-.5
  renderer.render(scene,camera)
}
