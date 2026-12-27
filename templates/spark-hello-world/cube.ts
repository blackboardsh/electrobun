import * as THREE from "electrobun/thumper"
import { keyDown, Key, prefersReducedMotion } from "electrobun/thunder"

const scene = new THREE.Scene()
const camera = new THREE.PerspectiveCamera(45, 1, 0.1, 100)
const renderer = new THREE.ThunderRenderer()
const material = new THREE.MeshLambertMaterial()
const box = new THREE.BoxGeometry(1, 1, 1)
const cube = new THREE.Mesh(box, material)
let velocity: f32 = 0.42

export function setup(): void {
  scene.background = 0x15162f
  material.faceColors = [0x8871ff, 0x9364ff, 0x24d6de, 0xff678d, 0xffa55e, 0xffb373]
  box.computeBoundingBox()
  cube.geometry = bevel(box)
  cube.rotation.set(0.52, 0.56, 0)
  scene.add(cube)
  addSparks()

  const sun = new THREE.DirectionalLight(0xfff3ea, 0.55)
  sun.position.set(-3, 5, 4)
  scene.add(sun)
  scene.add(new THREE.AmbientLight(0xe8eeff, 0.8))
  scene.add(backdrop())
}

export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  camera.aspect = aspect
  camera.position.z = 0.42 + 2.1 / Mathf.min(1, aspect)
  cube.rotation.x += dy * 0.015
  cube.rotation.y += dx * 0.015
  if (dx != 0) velocity = THREE.MathUtils.clamp(dx * 0.015 / Mathf.max(dt, 0.008), -6, 6)
  if (!pressed && !prefersReducedMotion()) cube.rotation.y += velocity * dt
  velocity = THREE.MathUtils.damp(velocity, 0.42, 2, dt)
  if (keyDown(Key.Left)) cube.rotation.y -= 2 * dt
  if (keyDown(Key.Right)) cube.rotation.y += 2 * dt
  if (keyDown(Key.Up)) cube.rotation.x -= 2 * dt
  if (keyDown(Key.Down)) cube.rotation.x += 2 * dt
  renderer.render(scene, camera)
}

// Round the edges of each face. More samples near the rim keep the bevel smooth.
function bevel(box: THREE.BoxGeometry): THREE.BufferGeometry {
  const shape = new THREE.BufferGeometry()
  const steps: f32[] = [0, 0.018, 0.042, 0.075, 0.5, 0.925, 0.958, 0.982, 1]
  const grid = new THREE.PlaneGeometry(1, 1, steps.length - 1, steps.length - 1)
  const white = new THREE.Color()
  const size = box.boundingBox.max
  const radius: f32 = 0.15 * Mathf.min(size.x, Mathf.min(size.y, size.z))
  const innerMax = size.clone().sub(new THREE.Vector3(radius, radius, radius))
  const innerMin = innerMax.clone().multiplyScalar(-1)
  for (let face = 0; face < 6; face++) {
    const start = box.positions[face * 4]
    const right = box.positions[face * 4 + 1].clone().sub(start)
    const up = box.positions[face * 4 + 3].clone().sub(start)
    const offset = shape.positions.length
    for (let i = 0; i < grid.positions.length; i++) {
      const x = steps[i % steps.length], y: f32 = 1 - steps[i / steps.length]
      const p = start.clone().addScaledVector(right, x).addScaledVector(up, y)
      // Each point sits one radius away from a smaller box.
      const center = p.clone().max(innerMin).min(innerMax)
      const normal = p.sub(center).normalize()
      shape.positions.push(center.addScaledVector(normal, radius))
      shape.normals.push(normal)
      const edge: f32 = 1 - normal.dot(box.normals[face * 4])
      const color = new THREE.Color(material.faceColors[face])
      color.multiplyScalar(0.72 + y * 0.33).lerp(white, edge * 1.9 + 0.2 * y * (1 - x))
      shape.colors.push(color)
    }
    for (let i = 0; i < grid.indices.length; i++) shape.indices.push(offset + grid.indices[i])
  }
  return shape
}

// Pinch a circle into a four-point spark on the two violet faces.
function addSparks(): void {
  const star = new THREE.CircleGeometry(1, 48)
  for (let i = 0; i < star.positions.length; i++) {
    const p = star.positions[i]
    p.set(p.x * p.x * p.x, p.y * p.y * p.y, 0)
  }
  const corner = box.boundingBox.max
  for (let side = -1; side <= 1; side += 2) {
    const spark = new THREE.Mesh(star)
    spark.material.doubleSided = true
    spark.scale.set(0.45 * corner.x, 0.56 * corner.y, 1)
    spark.position.z = (corner.z + 0.001) * f32(side)
    cube.add(spark)
  }
}

// Paint the light behind the cube once, when the scene is built.
function backdrop(): THREE.Mesh {
  const plane = new THREE.PlaneGeometry(5, 5, 32, 32)
  const glow = new THREE.Color(0x7770ee)
  const shadow = new THREE.Color(0x0d0b2c)
  for (let i = 0; i < plane.positions.length; i++) {
    const p = plane.positions[i]
    const color = new THREE.Color(scene.background)
    color.lerp(glow, Mathf.exp(-1.4 * p.lengthSq()))
    color.lerp(shadow, Mathf.exp(-4 * p.x * p.x - 46 * (p.y + 1.1) * (p.y + 1.1)))
    plane.colors.push(color)
  }
  const light = new THREE.Mesh(plane)
  light.position.z = -1
  return light
}
