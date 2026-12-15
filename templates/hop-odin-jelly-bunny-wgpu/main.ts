import { window, size as windowSize } from "electrobun"
import { pointerX, pointerY } from "electrobun/thunder"
import * as THREE from "electrobun/thumper"

const scene = new THREE.Scene()
const camera = new THREE.PerspectiveCamera(42, 1, .1, 40)
const renderer = new THREE.ThunderRenderer()
const ears: THREE.Mesh[] = []
const bunny = new THREE.Group()
const sphere = new THREE.SphereGeometry(1,16,12)
const fur: u32 = 0x6effd6, pink: u32 = 0xff898b, ink: u32 = 0x442647

function part(x: f32, y:f32, z:f32, w:f32, h:f32, d:f32, color:u32): THREE.Mesh {
  const m = new THREE.Mesh(sphere,new THREE.MeshLambertMaterial(color))
  m.position.set(x,y,z)
  m.scale.set(w,h,d)
  bunny.add(m)
  return m
}

export function start(): void {
  window("Jelly Bunny")
  windowSize(1100, 760)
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
    ears.push(part(s*.34,1.39,.12,.23,.73,.21,fur))
    ears.push(part(s*.34,1.40,.245,.14,.59,.11,pink))
    part(s*.52,-1.24,.19,.31,.25,.45,fur)
    part(s*.52,-.55,.35,.21,.42,.23,fur).rotation.z = s*.4
  }
}
let stretch: f32 = 0, velocity: f32 = 0, stiffness: f32 = 90
let x: f32 = 0, y: f32 = 0, vx: f32 = 0, vy: f32 = 0
let bend: f32 = 0, angular: f32 = 0, gravity: f32 = 15
let held = false, wasPressed = false
let ox: f32 = 0, oy: f32 = 0

export function soften(): void { stiffness = stiffness > 65 ? 40 : 90 }
export function moon(): void { gravity = gravity > 10 ? 5 : 15 }
export function jump(): void { vy = 6 }
export function reset(): void {
  x = y = vx = vy = stretch = velocity = angular = bend = 0
  held = false
  gravity = 15
  stiffness = 90
}

function clamp(n: f32, low: f32, high: f32): f32 {
  return Mathf.min(high, Mathf.max(low, n))
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  camera.aspect = aspect
  camera.position.z = 9 / Mathf.min(aspect,1)
  camera.updateProjectionMatrix()
  dt = clamp(dt,.001,.05)
  const half = camera.position.z * .383864
  const side = half * aspect - 1
  const floor = f32(1.65) - half
  const top = half - 2
  const px = pointerX() * half * aspect, py = pointerY() * half

  if (pressed && !wasPressed) {
    ox = x-px
    oy = y-py
    held = ox*ox + oy*oy*.35 < 1.25
  }
  wasPressed = pressed != 0
  if (!pressed) held = false
  if (held) {
    // Preserve the grab offset and carry the last few motion samples into release.
    const tx = clamp(px+ox,-side,side), ty = clamp(py+oy,floor,top)
    vx = vx*.45 + clamp((tx-x)/dt,-14,14)*.55
    vy = vy*.45 + clamp((ty-y)/dt,-14,14)*.55
    x = tx
    y = ty
  } else {
    vy -= gravity*dt
    x += vx*dt
    y += vy*dt
    if (x < -side || x > side) {
      x = clamp(x,-side,side)
      velocity += Mathf.abs(vx)*.32
      vx *= -.69
    }
    if (y < floor || y > top) {
      y = clamp(y,floor,top)
      if (Mathf.abs(vy) > 1) velocity -= Mathf.abs(vy)*.58
      vy = Mathf.abs(vy) < 1 ? 0 : -vy*.56
      vx *= .84
    }
  }

  // Independent damped springs for the body and ears. Preserve body volume.
  const target: f32 = held ? vy*.035 : 0
  velocity += (stiffness*(target-stretch) - 5*velocity)*dt
  stretch = clamp(stretch+velocity*dt,-.38,.49)
  angular += (56*(vx*.05-bend)-6*angular)*dt
  bend = clamp(bend+angular*dt,-.68,.68)
  const sy: f32 = 1+stretch, sx: f32 = 1/Mathf.sqrt(sy)
  bunny.scale.set(sx,sy,sx)
  bunny.position.set(x,y+(sy-1)*1.4,0)
  bunny.rotation.z = -bend*.22
  for (let k = 0; k < ears.length; k++) {
    const s: f32 = k < 2 ? -1 : 1
    ears[k].rotation.z = bend - s*(.18-stretch*.55)
    ears[k].position.x = s*.34 - bend*.58
  }
  renderer.render(scene,camera)
}
