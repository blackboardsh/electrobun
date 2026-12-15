import { window, text } from "electrobun"
import { pointerX, pointerY } from "electrobun/thunder"
import * as T from "electrobun/thumper"

const scene = new T.Scene()
const camera = new T.PerspectiveCamera(42, 1, 0.1, 60)
const renderer = new T.ThunderRenderer()
const palette: u32[] = [0xff926d, 0xa692ff, 0xffd770, 0x5de4bd, 0x7bd9ff, 0xf67dab]
const LIMIT = 18
const FLOOR: f32 = -2
const WIDTH: f32 = 4.25
const DEPTH: f32 = 2.5
const unit = new T.BoxGeometry()
const blockMaterial = new T.MeshLambertMaterial()
const blocks = new T.InstancedMesh(unit, blockMaterial, LIMIT)
const shade = new T.MeshBasicMaterial(0x100e28)
const shadows = new T.InstancedMesh(new T.CircleGeometry(1, 16), shade, LIMIT)
const colors = new T.Color()
const pose = new T.Matrix4()
const shadow = new T.Matrix4()
const flat = new T.Quaternion().setFromAxisAngle(new T.Vector3(1, 0, 0), -Mathf.PI / 2)
const scale = new T.Vector3()
const offset = new T.Vector3()
const bodies: Body[] = []
const sizes: f32[] = [0.42, 0.7, 1]
const rates: f32[] = [0, 0.3, 0.6, 1.2]
let rate = 1,
  size = 1,
  gravityOn = true
let timer: f32 = 0,
  seed: u32 = 5741
let held = -1,
  pressed = false

function random(): f32 {
  seed = seed * 1664525 + 1013904223
  return f32(seed >> 8) / 16777216
}

// Pixel art generated once. A single cached texture is shared across all cubes.
function stamp(): T.DataTexture {
  const image = new Uint8Array(32 * 32 * 4)
  const bunny = [
    "..##......##..",
    "..###....###..",
    "..###....###..",
    "...##....##...",
    "...########...",
    "..##########..",
    ".############.",
    "##############",
    "###..####..###",
    "###..####..###",
    "##############",
    ".#####..#####.",
    "..##########..",
    "....######....",
  ]
  for (let y = 0; y < 32; y++)
    for (let x = 0; x < 32; x++) {
      const i = (y * 32 + x) * 4
      const edge = min(min(x, 31 - x), min(y, 31 - y))
      let value: u8 = edge == 0 ? 133 : edge == 1 ? 230 : 255
      if (edge >= 2 && bunny[(y - 2) / 2].charAt((x - 2) / 2) == "#") value = 63
      image[i] = image[i + 1] = image[i + 2] = value
      image[i + 3] = 255
    }
  return new T.DataTexture(32, 32, image)
}

function stage(): void {
  scene.background = 0x19192f
  const sun = new T.DirectionalLight(0xffefd8, 0.73)
  sun.position.set(-3, 6, 4)
  scene.add(sun).add(new T.AmbientLight(0xe9ebff, 0.62))
  const deck = new T.Mesh(unit, new T.MeshLambertMaterial(0x514e7e))
  deck.position.y = FLOOR - 0.16
  deck.scale.set(WIDTH * 2, 0.32, DEPTH * 2)
  scene.add(deck)
  const stripes = new T.BufferGeometry()
  for (let i = -4; i <= 4; i++) {
    pose.makeScale(0.012, 0.01, DEPTH * 2).setPosition(offset.set(f32(i), FLOOR, 0))
    stripes.append(unit, pose)
  }
  for (let i = -2; i <= 2; i++) {
    pose.makeScale(WIDTH * 2, 0.01, 0.012).setPosition(offset.set(0, FLOOR, f32(i)))
    stripes.append(unit, pose)
  }
  scene.add(new T.Mesh(stripes, new T.MeshBasicMaterial(0x686696)))
  blocks.frustumCulled = shadows.frustumCulled = false
  blockMaterial.map = stamp()
  shade.transparent = true
  shade.opacity = 0.35
  scene.add(blocks).add(shadows)
}

export function start(): void {
  window("Physics Playground")
  stage()
  reset()
  labels()
}
function labels(): void {
  const speed = ["Paused", "300 ms", "600 ms", "1.2 s"]
  const width = ["Small", "Medium", "Large"]
  text("rate", speed[rate])
  text("size", width[size])
  text("gravity", gravityOn ? "Gravity on" : "Gravity off")
}
export function dropRate(): void {
  rate = (rate + 1) % rates.length
  timer = 0
  labels()
}
export function cubeSize(): void {
  size = (size + 1) % sizes.length
  labels()
}
export function gravity(): void {
  gravityOn = !gravityOn
  if (!gravityOn) for (let i = 0; i < bodies.length; i++) bodies[i].velocity.y = random() * 2 + 0.7
  labels()
}
export function reset(): void {
  bodies.length = 0
  timer = 0
  held = -1
  for (let i = 0; i < 12; i++) {
    addBlock()
    bodies[i].position.set((f32(i % 4) - 1.5) * 1.37, f32(i / 4) * 1.05 - 0.9, random() * 2.6 - 1.3)
  }
}
export function addBlock(): void {
  if (bodies.length == LIMIT) {
    bodies.splice(held == 0 ? 1 : 0, 1)
    if (held > 0) held--
  }
  bodies.push(new Body(sizes[size], palette[i32(random() * f32(palette.length))]))
}

class Body {
  position: T.Vector3 = new T.Vector3(random() * 5 - 2.5, 2.95, random() * 3 - 1.5)
  velocity: T.Vector3 = new T.Vector3(random() * 2 - 1, 0, random() - 0.5)
  angular: T.Vector3 = new T.Vector3(random() * 2 - 1, random() * 2 - 1, random() * 2 - 1)
  rotation: T.Quaternion = new T.Quaternion().setFromEuler(new T.Euler(random(), random(), random()))
  axes: T.Vector3[] = [new T.Vector3(), new T.Vector3(), new T.Vector3()]
  constructor(
    public width: f32,
    public color: u32,
  ) {
    this.basis()
  }
  basis(): void {
    this.axes[0].set(1, 0, 0).applyQuaternion(this.rotation)
    this.axes[1].set(0, 1, 0).applyQuaternion(this.rotation)
    this.axes[2].set(0, 0, 1).applyQuaternion(this.rotation)
  }
  extent(n: T.Vector3): f32 {
    return (
      this.width *
      0.5 *
      (Mathf.abs(this.axes[0].dot(n)) + Mathf.abs(this.axes[1].dot(n)) + Mathf.abs(this.axes[2].dot(n)))
    )
  }
}

const horizontal = new T.Vector3(1, 0, 0)
const vertical = new T.Vector3(0, 1, 0)
const depth = new T.Vector3(0, 0, 1)
const axis = new T.Vector3(),
  normal = new T.Vector3()
const separation = new T.Vector3(),
  relative = new T.Vector3()
const turn = new T.Quaternion()
let penetration: f32 = 0

// Separating axis test for two oriented cubes. Keep the minimum translation
// axis so that a glancing impact slides along the other cube's face.
function overlap(a: Body, b: Body, n: T.Vector3): bool {
  const d = separation.dot(n)
  const amount = a.extent(n) + b.extent(n) - Mathf.abs(d)
  if (amount <= 0) return false
  if (amount < penetration) {
    penetration = amount
    normal.copy(n)
    if (d < 0) normal.negate()
  }
  return true
}

function collide(a: Body, b: Body, lockedA: bool, lockedB: bool): void {
  separation.subVectors(a.position, b.position)
  const radius = (a.width + b.width) * 0.867
  if (separation.lengthSq() >= radius * radius) return
  penetration = Infinity
  for (let i = 0; i < 3; i++) {
    if (!overlap(a, b, a.axes[i]) || !overlap(a, b, b.axes[i])) return
  }
  for (let i = 0; i < 3; i++)
    for (let j = 0; j < 3; j++) {
      axis.crossVectors(a.axes[i], b.axes[j])
      if (axis.lengthSq() > 0.000001 && !overlap(a, b, axis.normalize())) return
    }
  const wa: f32 = lockedA ? 0 : 1 / (a.width * a.width * a.width)
  const wb: f32 = lockedB ? 0 : 1 / (b.width * b.width * b.width)
  const share: f32 = 1 / (wa + wb)
  a.position.addScaledVector(normal, penetration * wa * share)
  b.position.addScaledVector(normal, -penetration * wb * share)
  const speed = relative.subVectors(a.velocity, b.velocity).dot(normal)
  if (speed >= 0) return
  const impulse = -speed * share * (speed < -0.8 ? 1.48 : 1)
  relative.addScaledVector(normal, -speed).multiplyScalar(Mathf.min(0.24 * share, impulse * 0.3))
  axis.crossVectors(normal, relative)
  if (!lockedA) {
    a.velocity.addScaledVector(normal, impulse * wa).addScaledVector(relative, -wa)
    a.angular.addScaledVector(axis, (wa / a.width) * 0.5)
  }
  if (!lockedB) {
    b.velocity.addScaledVector(normal, -impulse * wb).addScaledVector(relative, wb)
    b.angular.addScaledVector(axis, (wb / b.width) * 0.5)
  }
}

function walls(b: Body): void {
  const p = b.position,
    v = b.velocity
  const x = WIDTH - b.extent(horizontal),
    z = DEPTH - b.extent(depth),
    r = b.extent(vertical)
  if (p.y < FLOOR + r) {
    p.y = FLOOR + r
    if (v.y < 0) v.y = v.y < -0.7 ? -v.y * 0.52 : 0
    v.x *= 0.94
    v.z *= 0.94
    b.angular.multiplyScalar(0.91)
  }
  if (p.y > 3.65 - r) {
    p.y = 3.65 - r
    v.y = -Mathf.abs(v.y) * 0.7
  }
  if (Mathf.abs(p.x) > x) {
    if (v.x * p.x > 0) v.x *= -0.72
    p.x = T.MathUtils.clamp(p.x, -x, x)
  }
  if (Mathf.abs(p.z) > z) {
    if (v.z * p.z > 0) v.z *= -0.72
    p.z = T.MathUtils.clamp(p.z, -z, z)
  }
}

function step(dt: f32): void {
  for (let i = 0; i < bodies.length; i++) {
    if (i == held) continue
    const b = bodies[i]
    if (gravityOn) b.velocity.y -= 9.81 * dt
    b.position.addScaledVector(b.velocity, dt)
    const speed = b.angular.length()
    if (speed > 0.01) {
      axis.copy(b.angular).divideScalar(speed)
      turn.setFromAxisAngle(axis, speed * dt)
      b.rotation.premultiply(turn).normalize()
      b.angular.multiplyScalar(1 - 0.3 * dt)
      b.basis()
    }
    walls(b)
  }
  for (let i = 0; i < bodies.length; i++) {
    for (let j = 0; j < i; j++) collide(bodies[i], bodies[j], i == held, j == held)
    walls(bodies[i])
  }
}

const pick = new T.Raycaster()
const mouse = new T.Vector2()
const plane = new T.Plane()
const grab = new T.Vector3(),
  target = new T.Vector3()
const forward = new T.Vector3()
function drag(dt: f32, down: bool): void {
  if (down) {
    mouse.set(pointerX(), pointerY())
    pick.setFromCamera(mouse, camera)
    if (!pressed) {
      const hits = pick.intersectObject(blocks)
      if (hits.length) {
        const hit = hits[0]
        held = hit.instanceId
        grab.subVectors(hit.point, bodies[held].position)
        plane.setFromNormalAndCoplanarPoint(
          forward.set(0, 0, 1).applyQuaternion(camera.quaternion),
          hit.point,
        )
      }
    }
    if (held >= 0 && pick.ray.intersectPlane(plane, target)) {
      const b = bodies[held]
      target.sub(grab)
      b.velocity.subVectors(target, b.position).divideScalar(Mathf.max(dt, 0.008))
      const speed = b.velocity.length()
      if (speed > 12) b.velocity.multiplyScalar(12 / speed)
      b.position.copy(target)
      b.angular.set(-b.velocity.y, b.velocity.x, 0).multiplyScalar(0.32)
      walls(b)
    }
  } else held = -1
  pressed = down
}

function syncModels(): void {
  blocks.count = shadows.count = bodies.length
  for (let i = 0; i < bodies.length; i++) {
    const b = bodies[i],
      p = b.position
    blocks.setMatrixAt(i, pose.compose(p, b.rotation, scale.setScalar(b.width)))
    blocks.setColorAt(i, colors.setHex(i == held ? 0xffffff : b.color))
    const r = (b.width * 0.65) / (1 + 0.12 * (p.y - FLOOR))
    shadows.setMatrixAt(i, shadow.compose(offset.set(p.x, FLOOR + 0.012, p.z), flat, scale.set(r, r, 1)))
  }
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, down: i32): void {
  camera.aspect = aspect
  camera.position.set(0, 3.45, 10.5 / Mathf.min(1, aspect / 1.3))
  camera.lookAt(offset.set(0, 0.05, 0))
  if (rate > 0) {
    timer += dt
    if (timer >= rates[rate]) {
      timer -= rates[rate]
      addBlock()
    }
  }
  if (down && !pressed) syncModels()
  drag(dt, down != 0)
  const steps = max(1, i32(Mathf.ceil(dt * 48)))
  for (let k = 0; k < steps; k++) step(dt / f32(steps))
  syncModels()
  renderer.render(scene, camera)
}
