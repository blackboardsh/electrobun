// node test-indexed.mjs [optional-output.wasm] also produces a native smoke guest.
import assert from 'node:assert/strict'
import { readFileSync, writeFileSync } from 'node:fs'
import { launch } from './guest.js'
import { compile } from './compiler.js'
import { retained, transfers } from './indexed.js'
import { indexedCPU } from './indexed-renderer.js'

const read = path => readFileSync(new URL('../../sdks/hop/' + path, import.meta.url), 'utf8')
const sdk = Object.fromEntries(['index.ts', 'thunder.ts'].map(name => [name,read(name)]))
const demo = `
import { RenderPass, IndexedGeometry, Texture, pointerX, pointerY, Key, keyDown } from 'electrobun/thunder'
let layered = false
export function layers(): void { layered = true }
const pass = new RenderPass(0x102030)
const coords = new Float32Array(44)
const elements = new Uint32Array(6)
const bitmap = new Uint8Array(16)
const mvp = new Float32Array(16)
const light = new Float32Array(9)
const mesh = new IndexedGeometry(coords,elements)
const texture = new Texture(2,2,bitmap)

export function setup(): void {
  const points: f32[] = [-.8,-.8,  .8,-.8,  .8,.8,  -.8,.8]
  for (let i=0;i<4;i++) {
    const p = 11*i
    coords[p] = points[2*i]
    coords[p+1] = points[2*i+1]
    coords[p+2] = .5
    coords[p+3] = coords[p+4] = coords[p+5] = 1
    coords[p+8] = 1
    coords[p+9] = i == 1 || i == 2 ? 1 : 0
    coords[p+10] = i >= 2 ? 0 : 1
    bitmap[i*4+3] = 255
    mvp[i*5] = 1
  }
  bitmap[0] = bitmap[5] = bitmap[10] = 255
  bitmap[12] = bitmap[13] = bitmap[14] = 255
  elements[1]=1; elements[2]=2; elements[4]=2; elements[5]=3
  light[2]=1; light[6]=1; light[7]=.5; light[8]=1
}
export function frame(dt:f32, aspect:f32, dx:f32, dy:f32, pressed:i32):void {
  if (layered) {
    mvp[13] = 0
    mvp[0] = .5
    mvp[12] = -.5
    mvp[14] = 0
    pass.draw(mesh, mvp, 0xffffff, false, null, light, texture)
    mvp[12] = .5
    pass.draw(mesh, mvp, 0xffffff, false, null, light, texture)
    mvp[12] = -.5
    mvp[14] = -.2
    pass.draw(mesh, mvp, 0xffffff, false, null, light, null, .5, true)
  } else {
    mvp[12] = keyDown(Key.Left) ? -1 : dx + pointerX()
    mvp[13] = keyDown(Key.Space) ? 1 : pointerY()
    pass.draw(mesh, mvp, 0xffffff, false, null, light, texture)
  }
  pass.present()
  if (pressed) { texture.dispose(); mesh.dispose() }
}
`
const wasm = await compile({ 'main.ts': read('starter/main.ts') + '\nexport { layers } from "./cube"', 'cube.ts': demo }, sdk)
if (process.argv[2]) writeFileSync(process.argv[2], wasm)
if (process.argv[3]) writeFileSync(process.argv[3], await compile({
  'main.ts':read('starter/main.ts'), 'cube.ts':demo.replace('layered = false', 'layered = true'),
}, sdk))
const run = launch(await WebAssembly.compile(wasm))
run('start')
function frame(dx = 0, pressed = 0) {
  const commands = run('frame', [.016,1,dx,0,pressed])
  if (pressed) assert.deepEqual(commands[1].value.releases, [2,1])
  return structuredClone(commands,{ transfer:transfers(commands) })[0].value
}
let pixels
const cpu = indexedCPU({
  createImageData: (width,height) => ({ width,height,data:new Uint8ClampedArray(width*height*4) }),
  putImageData: image => { pixels = image.data },
}, { width: 10, height: 10 })
const at = (x,y) => [...pixels.slice(4*(y*10+x),4*(y*10+x+1))]
const first = frame()
assert.equal(first.updates.length, 2)
cpu.draw(first)
assert.deepEqual(at(0,0), [16,32,48,255])
assert.deepEqual(at(2,2), [255,0,0,255])
assert.deepEqual(at(7,2), [0,128,0,255])
assert.deepEqual(at(2,7), [0,0,255,255])
assert.deepEqual(at(7,7), [255,128,255,255])
const second = frame(.6,1)
assert.equal(second.updates.length, 0)
assert.equal(second.draws.byteLength, 192)
cpu.draw(second)
assert.deepEqual(at(2,2), [16,32,48,255])
assert.equal(frame().updates.length, 2)
const pointer = run('frame', [.01,1,0,0,0,.75,-.25,0])[0].value
assert.equal(pointer.draws[12], .75)
assert.equal(pointer.draws[13], -.25)
const keys = run('frame', [.01,1,0,0,0,.75,-.25,17])[0].value
assert.equal(keys.draws[12], -1)
assert.equal(keys.draws[13], 1)
run('layers')
cpu.draw(frame())
assert.deepEqual(at(1,2), [255,64,128,255])
assert.deepEqual(at(6,2), [255,0,0,255])
assert.deepEqual(at(8,7), [255,128,255,255])
cpu.dispose()
const mem = new ArrayBuffer(4096)
const host = retained(() => mem, () => true)
const floats = new Float32Array(mem)
assert.throws(() => host.resource(0, 0, 65537, 0, 3))
assert.throws(() => host.resource(-1, 0, 2049, 0, 1))
new Uint32Array(mem)[0] = 3
assert.throws(() => host.resource(0, 100, 3, 0, 3))
floats[0] = 0
floats[44] = host.resource(0, 256, 3, 0, 3)
floats[45] = floats[44]
assert.throws(() => host.indexed(0, 1, 0))
floats[45] = 0
floats[0] = NaN
assert.throws(() => host.indexed(0, 1, 0))
assert.throws(() => host.indexed(0, 1025, 0))
console.log('Thunder indexed uploads, transforms, texture sampling, lighting, disposal and validation passed')

// Each scene starts with an independent handle table, even in one Wasm guest.
const multi = launch(await WebAssembly.compile(await compile({
  'one.ts': demo, 'two.ts': demo,
  'main.ts': `
    import * as a from './one'
    import * as b from './two'
    import { currentUIWindowId } from 'electrobun'
    export function start(): void { a.setup(); b.setup() }
    export function frame(dt:f32, aspect:f32, dx:f32, dy:f32, pressed:i32):void {
      if (currentUIWindowId() == 1) a.frame(dt,aspect,dx,dy,pressed)
      else b.frame(dt,aspect,dx,dy,pressed)
    }`,
}, sdk)), {})
multi('start')
const sceneFrame = (id, pressed = 0) => multi('frame', [.016,1,0,0,pressed], undefined,
  {handles:{windows:new Map(), currentUI:id, latest:0}}, id)
for (const id of [1,2]) assert.deepEqual(sceneFrame(id)[0].value.updates.map(u => u.id), [1,2])
assert.deepEqual(sceneFrame(1,1)[1].value.releases, [2,1])
multi.releaseScene(1)
assert.equal(sceneFrame(2)[0].value.updates.length, 0)
