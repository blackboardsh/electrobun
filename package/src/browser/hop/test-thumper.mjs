// Run with Node. --three adds upstream parity checks using kitchen's dev dependency.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { compile } from './compiler.js'
import { launch } from './guest.js'
import { indexedCPU } from './indexed-renderer.js'

const read = (name) => readFileSync(new URL('../../sdks/hop/' + name, import.meta.url), 'utf8')
const sdk = { 'thunder.ts': read('thunder.ts'), 'thumper.ts': read('thumper.ts') }
const fromThumper = 'import * as T from "electrobun/thumper"\n'
const binary = await compile(
  fromThumper +
    `
function close(a: f32, b: f32): void { assert(Mathf.abs(a-b) < .0001) }

const scene = new T.Scene()
const camera = new T.PerspectiveCamera(51,1.6,.1,200)
const group = new T.Group()
const mesh = new T.Mesh(new T.BoxGeometry(1,2,3))

export function setup(): void {
  group.position.set(-2,1,3)
  group.rotation.set(.3,-.9,.1)
  group.scale.set(1.1,.7,1.2)
  mesh.position.set(.1,.8,-.3)
  mesh.rotation.set(.5,.7,.9)
  mesh.scale.set(2,1,-1)
  mesh.name = "child"
  scene.add(group)
  group.add(mesh)
  camera.position.set(3,2,10)
  camera.lookAt(new T.Vector3(-.5,.7,0))
  scene.updateMatrixWorld()
  camera.updateMatrixWorld()
  assert(scene.getObjectByName("child") == mesh)
  const world = mesh.localToWorld(new T.Vector3(.2,.3,-.9))
  close(world.clone().project(camera).unproject(camera).distanceTo(world), 0)
  close(mesh.worldToLocal(world).distanceTo(new T.Vector3(.2,.3,-.9)), 0)
  const m = mesh.matrixWorld.clone()
  m.multiplyMatrices(m, m.clone().invert())
  for (let i=0; i<16; i++) close(m.elements[i], i%5 == 0 ? 1 : 0)
  assert(mesh.matrixWorld.determinant() < 0)
}
export function cyclic(): void { mesh.add(scene) }
export function matrix(which: i32, i: i32): f32 {
  if (which == 0) return mesh.matrixWorld.elements[i]
  if (which == 1) return camera.matrixWorldInverse.elements[i]
  if (which == 2) return camera.projectionMatrix.elements[i]
  if (which == 3) return new T.Matrix3().getNormalMatrix(mesh.matrixWorld).elements[i]
  return new T.OrthographicCamera(-3,5,2,-1,0,40).projectionMatrix.elements[i]
}

export function animation(): void {
  const scene = new T.Scene(), mesh = new T.Mesh(new T.BoxGeometry());
  mesh.name = "box"
  scene.add(mesh)
  const clip = new T.AnimationClip("move",-1,[
    new T.VectorKeyframeTrack("box.position",[0,1,2],[0,0,0,1,0,0,1,2,0]),
    new T.QuaternionKeyframeTrack("box.quaternion",[0,2],[0,0,0,1,0,1,0,0]),
    new T.NumberKeyframeTrack(".scale[y]",[0,2],[1,3]),
  ])
  const mixer = new T.AnimationMixer(scene)
  const action = mixer.clipAction(clip).play()
  assert(clip.duration==2)
  mixer.update(1)
  assert(mesh.position.x==1 && scene.scale.y==2)
  assert(Mathf.abs(mesh.quaternion.y-.70710678)<.0001)
  action.paused=true
  mixer.update(1)
  assert(action.time==1)
  action.paused=false
  mixer.update(1.5)
  assert(mesh.position.x==.5)
  action.loop=false
  mixer.update(3)
  assert(mesh.position.y==2 && !action.isRunning())
  mixer.stopAllAction()
  assert(action.time == 0)
}

export function transforms(): void {
  const pos = new T.Vector3(), rot = new T.Quaternion(), scale = new T.Vector3()
  const m = mesh.matrix.clone().decompose(pos,rot,scale)
  const rebuilt = new T.Matrix4().compose(pos,rot,scale)
  for(let i = 0; i < 16; i++) close(m.elements[i],rebuilt.elements[i])
  const box = new T.Box3().setFromObject(scene)
  assert(box.containsPoint(mesh.getWorldPosition(new T.Vector3())))
  scene.add(mesh)
  assert(group.children.length == 0 && mesh.parent == scene)
  scene.clear()
  assert(mesh.parent == null && group.parent == null)
  const q = new T.Quaternion().setFromAxisAngle(new T.Vector3(0,1,0),Mathf.PI/2)
  mesh.quaternion.copy(q)
  close(mesh.rotation.y,Mathf.PI/2)
  const v = new T.Vector3(0,0,1)
  v.applyQuaternion(q)
  close(v.x,1)
  const half = new T.Quaternion().slerp(q,.5)
  close(Mathf.abs(half.clone().multiply(half).dot(q)),1)
  close(half.clone().invert().multiply(half).w,1)
  mesh.rotation.set(0,0,0)
  close(mesh.quaternion.w,1)
  const basis = new T.Vector3(1,0,0).cross(new T.Vector3(0,1,0))
  close(basis.z,1)
  const c = new T.Color(0xff8000)
  assert(c.getHex() == 0xff8000)
  close(T.MathUtils.radToDeg(T.MathUtils.degToRad(56)),56)
  close(T.MathUtils.damp(1,2,0,1),1)
}

export function geometry(): void {
  const shapes: T.BufferGeometry[] = [
    new T.BoxGeometry(), new T.PlaneGeometry(1,2,3,4), new T.SphereGeometry(2,12,8),
    new T.CylinderGeometry(.5,1,1,12), new T.ConeGeometry(1,1,12),
    new T.RingGeometry(.2,1,12), new T.CircleGeometry(1,12), new T.TorusGeometry(1,.2,12,12),
    new T.CapsuleGeometry(), new T.TorusKnotGeometry(1,.18), new T.TetrahedronGeometry(),
    new T.OctahedronGeometry(), new T.IcosahedronGeometry(1,1)
  ]
  const counts = [12,24,168,48,24,24,12,288,128,1024,4,8,80]
  const u = new T.Vector3(), v = new T.Vector3()
  for (let i = 0; i < shapes.length; i++) {
    const g = shapes[i]
    assert(g.count == counts[i]*3 && g.normals.length == g.positions.length)
    assert(g.uvs.length == g.positions.length)
    g.computeBoundingSphere()
    for (let j = 0; j < g.count; j+=3) {
      const a=g.index(j), b=g.index(j+1), c=g.index(j+2)
      const p=g.positions[a]
      u.subVectors(g.positions[b],p).cross(v.subVectors(g.positions[c],p))
      assert(u.dot(g.normals[a]) > 0)
      close(g.normals[a].length(),1)
      if (i>=10) assert(p.dot(g.normals[a]) > 0)
      assert(g.boundingBox.containsPoint(p))
      assert(g.boundingSphere.center.distanceTo(p) <= g.boundingSphere.radius + .00001)
    }
  }
  const custom = new T.BufferGeometry()
  const pos = new Float32Array(9)
  pos[3]=1
  pos[7]=1
  custom.setAttribute("position",new T.Float32BufferAttribute(pos,3))
  custom.computeVertexNormals()
  assert(custom.normals[0].z==1)
  custom.setIndex([0,1,2]).applyMatrix4(new T.Matrix4().makeTranslation(0,0,3))
  close(custom.boundingSphere.center.z,3)
}

export function picking(): void {
  const root = new T.Group()
  const front = new T.Mesh(new T.PlaneGeometry(2,2))
  const back = new T.Mesh(new T.PlaneGeometry(2,2))
  root.position.z = -1
  front.position.z = 1
  back.position.z = -1
  root.add(back).add(front)
  const caster = new T.Raycaster()
  const ortho = new T.OrthographicCamera(-1,1,1,-1,0,10)
  ortho.position.z = 2
  caster.setFromCamera(new T.Vector2(.5,.2),ortho)
  const hits = caster.intersectObject(root)
  assert(hits.length == 2 && hits[0].object == front)
  close(hits[0].distance,2)
  close(hits[0].uv!.x,.75)
  close(hits[0].uv!.y,.4)
  close(hits[1].distance,4)
  assert(caster.intersectObject(root,false).length == 0)
  front.layers.set(1)
  assert(caster.intersectObjects(root.children).length == 1)
  caster.far = 3
  assert(caster.intersectObject(root).length == 0)
  caster.layers.enable(1)
  const perspective = new T.PerspectiveCamera(60,1,.1,20)
  perspective.position.z = 2
  caster.setFromCamera(new T.Vector2(.1,.2),perspective)
  assert(caster.intersectObject(root).length == 1)
  const p = new T.Vector3()
  assert(caster.ray.intersectPlane(new T.Plane(new T.Vector3(0,0,1),0),p))
  close(p.z,0)
  const controls = new T.OrbitControls(perspective)
  controls.rotate(100,50).dolly(1.5).pan(.2,0).update()
  close(perspective.position.distanceTo(controls.target),3)
  caster.setFromCamera(new T.Vector2(),perspective)
  close(caster.ray.at(3,p).distanceTo(controls.target),0)
}
`,
  sdk,
)
const math = await WebAssembly.compile(binary)
assert.ok(WebAssembly.Module.imports(math).every((i) => i.module !== 'hop'))
const { exports: api } = await WebAssembly.instantiate(math, {
  env: {
    abort(msg, file, line, column) {
      throw Error('Wasm assertion at ' + line + ',' + column)
    },
  },
})
api.setup()
assert.throws(() => api.cyclic(), /Wasm assertion/)
if (process.argv.includes('--three')) {
  const T = createRequire(new URL('../../../../kitchen/package.json', import.meta.url))('three')
  const group = new T.Group()
  group.position.set(-2, 1, 3)
  group.rotation.set(0.3, -0.9, 0.1)
  group.scale.set(1.1, 0.7, 1.2)
  const mesh = new T.Mesh(new T.BoxGeometry(1, 2, 3))
  mesh.position.set(0.1, 0.8, -0.3)
  mesh.rotation.set(0.5, 0.7, 0.9)
  mesh.scale.set(2, 1, -1)
  group.add(mesh)
  group.updateMatrixWorld()
  const camera = new T.PerspectiveCamera(51, 1.6, 0.1, 200)
  camera.position.set(3, 2, 10)
  camera.lookAt(-0.5, 0.7, 0)
  camera.coordinateSystem = T.WebGPUCoordinateSystem
  camera.updateProjectionMatrix()
  camera.updateMatrixWorld()
  const ortho = new T.OrthographicCamera(-3, 5, 2, -1, 0, 40)
  ortho.coordinateSystem = T.WebGPUCoordinateSystem
  ortho.updateProjectionMatrix()
  const matrices = [
    mesh.matrixWorld,
    camera.matrixWorldInverse,
    camera.projectionMatrix,
    new T.Matrix3().getNormalMatrix(mesh.matrixWorld),
    ortho.projectionMatrix,
  ]
  matrices.forEach((m, k) =>
    m.elements.forEach((value, i) => {
      const actual = api.matrix(k, i)
      assert.ok(Math.abs(value - actual) < 1e-5, `matrix ${k}[${i}] ${actual} vs ${value}`)
    }),
  )
  console.log('World, view, normal, perspective and orthographic matrices match Three r' + T.REVISION)
}
api.animation()
api.transforms()
api.geometry()
api.picking()
console.log('Thumper hierarchy, transforms, winding, bounds, raycasting, controls and animation passed')

// Exercise the real guest boundary and verify pixels through Thunder's CPU path.
const sceneBinary = await compile(
  fromThumper +
    `
const scene = new T.Scene()
const group = new T.Group()
const camera = new T.OrthographicCamera(-1,1,1,-1,0,10)
const renderer = new T.WebGPURenderer()
const geometry = new T.PlaneGeometry()
const material = new T.MeshLambertMaterial()
const mesh = new T.Mesh(geometry,material)
const other = new T.Mesh(geometry,material)
const light = new T.DirectionalLight(0xffffff,.5)
const ambient = new T.AmbientLight(0xffffff,.25)
const pixels = new Uint8Array(16)
const texture = new T.DataTexture(2,2,pixels)
export function start(): void {
  scene.background = 0x120709
  camera.position.z = 3
  pixels[0]=pixels[5]=pixels[10]=255
  pixels[12]=pixels[13]=pixels[14]=255
  for (let i=0; i<4; i++) pixels[4*i+3]=255
  material.map = texture
  light.position.set(0,0,2)
  scene.add(light).add(ambient).add(group)
  group.add(mesh).add(other)
  other.position.x = 10
}
export function frame(mode: i32): void {
  if (mode==1) other.position.x=.4
  if (mode==2) group.visible=false
  if (mode==3) {
    group.visible=true
    other.layers.set(2)
    mesh.scale.x=-1
    geometry.positions[0].x=-.45
    geometry.needsUpdate=true
  }
  if (mode==4) {
    geometry.dispose()
    texture.dispose()
    scene.remove(group)
  }
  renderer.render(scene,camera)
  assert(renderer.info.calls == (mode==2 || mode==4 ? 0 : mode==1 ? 2 : 1))
  assert(renderer.info.triangles == renderer.info.calls * 2)
}
`,
  sdk,
)
const run = launch(await WebAssembly.compile(sceneBinary))
run('start')
const frame = (mode) => run('frame', [mode])[0].value
const initial = frame(0)
assert.equal(initial.updates.length, 2)
assert.equal(initial.draws.length, 48)
let pixels
const cpu = indexedCPU(
  {
    createImageData: (width, height) => ({ width, height, data: new Uint8ClampedArray(width * height * 4) }),
    putImageData: (image) => {
      pixels = image.data
    },
  },
  { width: 16, height: 16 },
)
const at = (x, y) => [...pixels.slice(4 * (16 * y + x), 4 * (16 * y + x + 1))]
cpu.draw(initial)
assert.deepEqual(at(0, 0), [18, 7, 9, 255])
assert.deepEqual(at(5, 5), [191, 0, 0, 255])
assert.deepEqual(at(10, 5), [0, 191, 0, 255])
assert.deepEqual(at(5, 10), [0, 0, 191, 255])
const shared = frame(1)
assert.equal(shared.updates.length, 0)
assert.equal(shared.draws.length, 96)
assert.equal(shared.draws[44], shared.draws[92])
assert.equal(shared.draws[45], shared.draws[93])
assert.equal(frame(2).draws.length, 0)
const changed = frame(3)
assert.equal(changed.updates.length, 1)
assert.equal(changed.draws.length, 48)
cpu.draw(changed)
assert.deepEqual(at(5, 5), [0, 191, 0, 255])
const disposed = frame(4)
assert.equal(disposed.updates.length, 2)
assert.ok(disposed.updates.every((u) => Object.keys(u).length === 1))
cpu.draw(disposed)
cpu.dispose()
console.log('Thumper retained geometry, culling, layers, UVs, lighting, resource reuse and disposal passed')

const instanced = await compile(
  fromThumper +
    `
const scene = new T.Scene()
const camera = new T.OrthographicCamera(-1,1,1,-1,0,10)
const renderer = new T.ThunderRenderer()
const geometry = new T.PlaneGeometry()
const glass = new T.MeshBasicMaterial()
const batch = new T.InstancedMesh(geometry,glass,3)
export function start(): void {
  glass.opacity=.5
  glass.transparent=true
  camera.position.z=4
  batch.setMatrixAt(0,new T.Matrix4().makeTranslation(0,0,1))
  batch.setMatrixAt(1,new T.Matrix4().makeTranslation(0,0,-1))
  batch.setColorAt(0,new T.Color(0xff0000))
  batch.setColorAt(1,new T.Color(0x00ff00))
  batch.count=2
  const background = new T.Mesh(geometry,new T.MeshBasicMaterial(0x0000ff))
  background.position.z=-2
  scene.add(batch).add(background)
  const caster=new T.Raycaster()
  caster.setFromCamera(new T.Vector2(.2,.1),camera)
  const hits=caster.intersectObject(batch)
  assert(hits.length == 2 && hits[0].instanceId == 0 && hits[1].instanceId == 1)
}
export function frame(): void { renderer.render(scene,camera) }
`,
  sdk,
)
const drawInstanced = launch(await WebAssembly.compile(instanced))
drawInstanced('start')
const [{ value: pass }] = drawInstanced('frame', [])
assert.equal(pass.updates.length, 1)
assert.equal(pass.draws.length, 48 * 3)
assert.deepEqual(
  [0, 48, 96].map((i) => pass.draws[i + 31]),
  [1, 0.5, 0.5],
)
assert.deepEqual(
  [0, 48, 96].map((i) => [...pass.draws.slice(i + 40, i + 43)]),
  [
    [0, 0, 1],
    [0, 1, 0],
    [1, 0, 0],
  ],
)
assert.equal(drawInstanced('frame', [])[0].value.updates.length, 0)
console.log('Instanced picking, tinting, opaque-first and transparent depth sorting passed')

// In-memory fixture with interleaved attributes, a nonzero view offset,
// nested transforms and two instances referencing the same mesh.
const geometryBinary = await compile(
  fromThumper +
    `
const buffer = new Uint8Array(65536)
export function pointer(): usize { return buffer.dataStart }
export function load(bytes: i32): i32 {
  const result = new T.GLTFLoader().parse(buffer.subarray(1,1+bytes))
  if (!result) return 0
  const box = new T.Box3().setFromObject(result.scene)
  return box.isEmpty() ? -1 : 1
}
export function inspect(bytes: i32): void {
  const scene = new T.GLTFLoader().parse(buffer.subarray(1,1+bytes))!.scene
  const mesh = <T.Mesh>scene.getObjectByName("child ☀")!.children[0]
  const copy = <T.Mesh>scene.getObjectByName("copy")!.children[0]
  assert(mesh.geometry == copy.geometry)
  assert(mesh.material.color == 0xff8000 && mesh.material.doubleSided)
  assert(mesh.geometry.normals[0].z==1 && mesh.geometry.uvs[1].x==1)
  assert(mesh.geometry.colors[0].getHex()==0xff0000)
  const box = new T.Box3().setFromObject(scene)
  assert(box.min.equals(new T.Vector3(-1,0,0)) && box.max.equals(new T.Vector3(3,4,0)))
}
`,
  sdk,
)
const {
  instance: { exports: loader },
} = await WebAssembly.instantiate(geometryBinary, {
  env: {
    abort(_, __, line) {
      throw Error('GLB assertion at ' + line)
    },
  },
})
const json = {
  asset: { version: '2.0' },
  buffers: [{ byteLength: 82 }],
  bufferViews: [
    { buffer: 0, byteOffset: 4, byteStride: 24, byteLength: 72 },
    { buffer: 0, byteOffset: 76, byteLength: 6 },
  ],
  accessors: [
    { bufferView: 0, count: 3, type: 'VEC3', componentType: 5126 },
    { bufferView: 0, byteOffset: 12, count: 3, type: 'VEC2', componentType: 5126 },
    { bufferView: 0, byteOffset: 20, count: 3, type: 'VEC4', componentType: 5121, normalized: true },
    { bufferView: 1, count: 3, type: 'SCALAR', componentType: 5123 },
  ],
  materials: [{ pbrMetallicRoughness: { baseColorFactor: [1, 0.5, 0, 1] }, doubleSided: true }],
  meshes: [
    { primitives: [{ attributes: { POSITION: 0, TEXCOORD_0: 1, COLOR_0: 2 }, indices: 3, material: 0 }] },
  ],
  nodes: [
    { children: [1], translation: [2, 3, 0] },
    { name: 'child ☀', mesh: 0 },
    { name: 'copy', mesh: 0, matrix: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, -1, 0, 0, 1] },
  ],
  scenes: [{ nodes: [0, 2] }],
  scene: 0,
}
const bin = Buffer.alloc(84)
for (let i = 0; i < 3; i++) {
  const k = 4 + 24 * i
  bin.writeFloatLE(i === 1 ? 1 : 0, k)
  bin.writeFloatLE(i === 2 ? 1 : 0, k + 4)
  bin.writeFloatLE(i === 1 ? 1 : 0, k + 12)
  bin.writeFloatLE(i === 2 ? 1 : 0, k + 16)
  bin[k + 20 + i] = bin[k + 23] = 255
  bin.writeUInt16LE(i, 76 + 2 * i)
}
function glb(manifest = json, data = bin) {
  const raw = Buffer.from(
    typeof manifest === 'string' ? manifest : JSON.stringify(manifest).replace('☀', '\\u2600'),
  )
  const n = (raw.length + 3) & ~3
  const bytes = Buffer.alloc(28 + n + data.length, 32)
  for (const [offset, value] of [
    [0, 0x46546c67],
    [4, 2],
    [8, bytes.length],
    [12, n],
    [16, 0x4e4f534a],
    [20 + n, data.length],
    [24 + n, 0x004e4942],
  ])
    bytes.writeUInt32LE(value, offset)
  raw.copy(bytes, 20)
  data.copy(bytes, 28 + n)
  return bytes
}
function parse(bytes) {
  new Uint8Array(loader.memory.buffer, loader.pointer() + 1, bytes.length).set(bytes)
  return loader.load(bytes.length)
}
const valid = glb()
assert.equal(parse(valid), 1)
loader.inspect(valid.length)
const nonindexed = structuredClone(json)
delete nonindexed.meshes[0].primitives[0].indices
assert.equal(parse(glb(nonindexed)), 1)
for (const mutate of [
  (j) => (j.nodes[1].children = [0]),
  (j) => (j.nodes[0].children = [1, 1]),
  (j) => (j.nodes[0].children = [10000]),
  (j) => (j.bufferViews[0].byteOffset = 2147483647),
  (j) => (j.bufferViews[0].byteStride = 2),
  (j) => (j.accessors[0].count = 2147483647),
  (j) => (j.accessors[0].sparse = {}),
  (j) => (j.accessors[0].type = 'VEC2'),
  (j) => (j.accessors[3].count = 2),
  (j) => (j.buffers[0].uri = 'another.bin'),
  (j) => (j.meshes[0].primitives[0].mode = 1),
  (j) => (j.extensionsRequired = ['KHR_draco_mesh_compression']),
]) {
  const bad = structuredClone(json)
  mutate(bad)
  assert.equal(parse(glb(bad)), 0)
}
assert.equal(parse(glb(json, Buffer.from(bin).fill(255, 76))), 0)
assert.equal(parse(glb(json, Buffer.from(bin).fill(255, 4, 8))), 0)
assert.equal(parse(glb('['.repeat(500) + ']'.repeat(500))), 0)
for (let i = 0; i < valid.length; i++) assert.equal(parse(valid.subarray(0, i)), 0)
// Corrupt every byte in turn. Benign edits may still describe valid models.
for (let i = 0; i < valid.length; i++) {
  const bytes = Buffer.from(valid)
  bytes[i] ^= 255
  parse(bytes)
}
console.log('GLB geometry, transforms, shared resources, malformed metadata and truncated buffers passed')
