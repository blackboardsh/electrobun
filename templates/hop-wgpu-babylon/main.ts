import { window, signal, text } from "electrobun"
import { Key, keyDown, pointerX } from "electrobun/thunder"
import * as T from "electrobun/thumper"

const scene = new T.Scene()
const renderer = new T.ThunderRenderer()
const camera = new T.PerspectiveCamera(40, 1, 0.1, 60)
const focus = new T.Vector3()
const bunny = new T.Group()
const ears = new T.Group()
const spring = new T.Group()
const sky = new T.Group()
const platforms: T.Group[] = []
const carrots: T.Group[] = []
const stars = new T.BufferGeometry()
const ball = new T.SphereGeometry(1, 8, 5)
const box = new T.BoxGeometry()
const cone = new T.ConeGeometry(1, 1, 7)
const cream: u32 = 0xfff8e8
const pink: u32 = 0xff829c
const mint: u32 = 0x64e7be
const dark: u32 = 0x362844
const SPACING: f32 = 2.5
const CENTER = 6
const TOTAL = 12

function part(
  parent: T.Object3D,
  geometry: T.BufferGeometry,
  color: u32,
  x: f32,
  y: f32,
  z: f32,
  w: f32,
  h: f32,
  d: f32,
): T.Mesh {
  const mesh = new T.Mesh(geometry, new T.MeshLambertMaterial(color))
  mesh.position.set(x, y, z)
  mesh.scale.set(w, h, d)
  parent.add(mesh)
  return mesh
}

// Collapse static, untextured parts to one draw per independently moving group.
function bake(group: T.Group): T.Mesh {
  const shape = new T.BufferGeometry()
  for (let i = 0; i < group.children.length; i++) {
    const part = <T.Mesh>group.children[i]
    part.updateMatrix()
    shape.append(part.geometry, part.matrix, part.material.color)
  }
  group.clear()
  const mesh = new T.Mesh(shape, new T.MeshLambertMaterial())
  group.add(mesh)
  return mesh
}

function buildBunny(): void {
  // All parts use local coordinates, with the origin at the bunny's feet.
  part(bunny, ball, cream, 0, 0.4, 0, 0.35, 0.39, 0.33)
  part(bunny, ball, cream, 0, 0.81, 0.06, 0.43, 0.38, 0.37)
  part(bunny, ball, pink, 0, 0.76, 0.44, 0.048, 0.035, 0.032)
  part(bunny, ball, cream, -0.34, 0.32, -0.15, 0.15, 0.15, 0.15)
  ears.position.y = 0.98

  for (let i = -1; i <= 1; i += 2) {
    const side = f32(i)
    part(ears, ball, cream, side * 0.18, 0.27, 0.01, 0.117, 0.39, 0.11).rotation.z = -side * 0.23
    part(ears, ball, pink, side * 0.19, 0.31, 0.084, 0.062, 0.27, 0.045).rotation.z = -side * 0.23
    part(bunny, ball, dark, side * 0.16, 0.85, 0.408, 0.044, 0.066, 0.032)
    part(bunny, ball, pink, side * 0.248, 0.733, 0.358, 0.06, 0.034, 0.025)
    part(bunny, ball, cream, side * 0.22, 0.112, 0.15, 0.17, 0.115, 0.21)
    part(bunny, ball, cream, side * 0.31, 0.45, 0.15, 0.1, 0.16, 0.11)
  }
  bake(bunny)
  bake(ears)
  bunny.add(ears)
  scene.add(bunny)
}

function buildSky(): void {
  const gradient = new T.PlaneGeometry(140, 27)
  const top = new T.Color(0x202250),
    bottom = new T.Color(0xf08ab2)
  gradient.colors = [top, top, bottom, bottom]
  const horizon = new T.Mesh(gradient)
  horizon.position.set(0, -2, -14)
  scene.add(horizon)
  const star = new T.PlaneGeometry(1, 1)
  const mat = new T.Matrix4()
  for (let i = 0; i < 88; i++) {
    const radius = (f32(i % 4) + 1) * 0.016
    const x = f32((i * 137) % 503) * 0.105 - 26
    const y = f32((i * 79) % 271) * 0.035 + 0.5
    mat.makeScale(radius, radius * 1.5, radius).setPosition(new T.Vector3(x, y, -11))
    stars.append(star, mat)
  }
  const moon = new T.Mesh(ball, new T.MeshBasicMaterial(0xffedb6))
  moon.position.set(5.4, 4.5, -8)
  moon.scale.setScalar(1.08)

  for (let i = 0; i < 23; i++) {
    const x = f32(i - 11) * 2.5
    const h = f32((i * 7) % 9) * 0.45
    part(sky, cone, i % 2 ? 0x635995 : 0x64558c, x, -4, -7, 4, 8 + h, 2)
    part(sky, cone, 0x49497b, x - 1, -4.2, -4, 3, 6 + h, 1.4)
  }
  bake(sky)
  sky.add(moon)
  sky.add(new T.Mesh(stars, new T.MeshBasicMaterial(0xffedc3)))
  scene.add(sky)
}

function buildLevel(): void {
  const heights: f32[] = [1.6, 0.7, 1.3, 0.2, 0.75, -0.14, 0, 0.55, 1.25, 0.4, 1.1, 0.45, 1.54]
  const vegetable = new T.Group()
  part(vegetable, cone, 0xff7627, 0, 0, 0, 0.176, 0.64, 0.176).rotation.z = Mathf.PI
  for (let j = -1; j <= 1; j++) {
    const dx = f32(j) * 0.11
    part(vegetable, ball, 0x8acf3a, dx, 0.4, 0, 0.06, 0.17, 0.055).rotation.z = -dx * 5
  }
  const model = bake(vegetable)
  let rock: T.Mesh | null = null
  for (let i = 0; i <= TOTAL; i++) {
    const island = i == CENTER ? spring : new T.Group()
    island.position.set(f32(i - CENTER) * SPACING, heights[i], 0)
    scene.add(island)
    platforms.push(island)
    const top = i == CENTER ? pink : mint
    const w: f32 = i == CENTER ? 2.36 : 1.94
    if (rock && i != CENTER) {
      island.add(new T.Mesh(rock.geometry, rock.material))
    } else {
      part(island, box, 0x655092, 0, -0.32, 0, w - 0.12, 0.45, 1.4)
      part(island, box, top, 0, -0.09, 0, w, 0.18, 1.5)
      part(island, cone, 0x463f76, 0, -0.82, 0, w * 0.49, 0.8, 0.76).rotation.z = Mathf.PI
      for (let j = 0; j < 4; j++) {
        part(island, box, top, -0.8 + f32(j) * 0.51, -0.18, 0.73, 0.13, 0.11 + f32((i + j) % 4) * 0.06, 0.07)
      }
      const merged = bake(island)
      if (i != CENTER) rock = merged
    }
    if (i != CENTER) {
      const carrot = new T.Group()
      carrot.add(new T.Mesh(model.geometry, model.material))
      carrot.position.y = 0.78
      island.add(carrot)
      carrots.push(carrot)
    }
  }
}

let time: f32 = 0,
  progress: f32 = 1,
  bounce: f32 = 0
let from = CENTER,
  to = CENTER,
  facing = 1,
  score = 0
let countdown: f32 = 0
let down = false
let hopHeld = false
let queued = 0

export function start(): void {
  window("Sky Hop")
  const sun = new T.DirectionalLight(0xffefdc, 0.66)
  sun.position.set(-4, 8, 5)
  scene.add(sun).add(new T.AmbientLight(0xffeeff, 0.65))
  scene.background = 0x302948
  buildSky()
  buildBunny()
  buildLevel()
  reset()
}

export function reset(): void {
  from = to = CENTER
  progress = 1
  score = queued = 0
  bounce = countdown = 0
  facing = 1
  for (let i = 0; i < carrots.length; i++) carrots[i].visible = true
  spring.position.y = 0
  bunny.position.set(0, 0, 0)
  camera.position.set(0, 2, 9)
  signal("score", 0)
  text("goal", "Collect 12 carrots and return to the pink spring")
}

export function left(): void {
  hop(-1)
}
export function right(): void {
  hop(1)
}
export function jump(): void {
  hop(facing)
}

function hop(direction: i32): void {
  if (countdown > 0) return
  if (progress < 1) {
    queued = direction
    return
  }
  if (to + direction < 0 || to + direction > TOTAL) direction = -direction
  facing = direction
  from = to
  to += direction
  progress = 0
}

function land(): void {
  bounce = 1
  if (to == CENTER) {
    if (score == TOTAL) {
      countdown = 5
      text("goal", "Well fed!   •   Next round in 5")
    } else text("goal", "Still hungry!   •   Collect all 12 carrots")
  } else {
    const carrot = carrots[to < CENTER ? to : to - 1]
    if (carrot.visible) {
      carrot.visible = false
      signal("score", ++score)
      text(
        "goal",
        score == TOTAL ? "Return to the pink spring" : "Collect 12 carrots and return to the pink spring",
      )
    }
    if (to == 0 || to == TOTAL) facing = -facing
  }
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  time += dt
  const space = keyDown(Key.Space) || keyDown(Key.Up)
  if (pressed && !down) hop(pointerX() < 0 ? -1 : 1)
  if (space && !hopHeld) jump()
  down = pressed != 0
  hopHeld = space
  if (progress >= 1 && countdown <= 0) {
    if (queued) {
      const d = queued
      queued = 0
      hop(d)
    } else if (keyDown(Key.Left)) left()
    else if (keyDown(Key.Right)) right()
    else if (pressed && Mathf.abs(pointerX()) > 0.12) hop(pointerX() < 0 ? -1 : 1)
  }
  if (progress < 1) {
    progress = Mathf.min(1, progress + dt / 0.46)
    if (progress == 1) land()
  }
  if (countdown > 0) {
    const last = i32(Mathf.ceil(countdown))
    countdown -= dt
    const next = i32(Mathf.ceil(countdown))
    if (countdown <= 0) reset()
    else if (last != next) text("goal", "Well fed!   •   Next round in " + next.toString())
  }
  bounce = Mathf.max(0, bounce - dt * 4)
  spring.position.y = countdown > 0 ? -0.55 + 0.14 * Mathf.cos(time * 8) : to == CENTER ? -0.18 * bounce : 0
  const a = platforms[from].position,
    b = platforms[to].position
  const arc: f32 = 4 * progress * (1 - progress)
  bunny.position.copy(a).lerp(b, progress)
  bunny.position.y += arc * 1.23
  const scale: f32 = 0.82 + f32(score) * 0.024
  const squash: f32 = bounce * 0.22 + 0.024 * Mathf.sin(time * 4)
  bunny.scale.set(scale * (1 + squash), scale * (1 - squash), scale)
  bunny.rotation.y = T.MathUtils.damp(bunny.rotation.y, f32(facing) * 0.48, 14, dt)
  bunny.rotation.z = -arc * f32(facing) * 0.14
  ears.rotation.z = f32(facing) * arc * 0.42 + Mathf.sin(time * 3) * 0.05
  for (let i = 0; i < carrots.length; i++) {
    carrots[i].position.y = 0.78 + Mathf.sin(time * 3 + f32(i)) * 0.09
    carrots[i].rotation.z = 0.25 * Mathf.sin(time * 2 + f32(i))
  }
  camera.position.x = T.MathUtils.damp(camera.position.x, bunny.position.x, 8, dt)
  camera.position.y = T.MathUtils.damp(camera.position.y, b.y * 0.65 + 2, 5, dt)
  camera.position.z = 9 / Mathf.min(1, aspect / 1.28)
  camera.aspect = aspect
  camera.lookAt(focus.set(camera.position.x, camera.position.y - 1, 0))
  // Skip off-screen platforms before traversing their descendants.
  const span = camera.position.z * aspect * 0.4 + 1.3
  for (let i = 0; i < platforms.length; i++) {
    platforms[i].visible = Mathf.abs(camera.position.x - platforms[i].position.x) < span
  }
  sky.position.x = camera.position.x * 0.54
  renderer.render(scene, camera)
}
