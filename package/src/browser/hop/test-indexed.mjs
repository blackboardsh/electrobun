// node test-indexed.mjs [optional-output.wasm] also produces a native smoke guest.
import assert from 'node:assert/strict'
import { readFileSync, writeFileSync } from 'node:fs'
import { launch } from './guest.js'
import { compile } from './compiler.js'
import { retained, transfers, sceneResources } from './indexed.js'
import { indexedCPU } from './indexed-renderer.js'
import { thunder } from './thunder.js'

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

// The same app geometry can appear in multiple windows with distinct caches.
const multi = launch(await WebAssembly.compile(wasm))
multi('start')
const assets = sceneResources()
const a = [], b = []
const left = {draw: frame => a.push(frame)}
const right = {draw: frame => b.push(frame)}
function paint(target, id, pressed = 0) {
  const commands = multi('frame', [.016,1,0,0,pressed], undefined, undefined, id)
  for (const c of structuredClone(commands,{transfer:transfers(commands)}))
    assets.draw(target,c.value)
}
paint(left,1)
paint(right,2)
paint(right,2)
assert.equal(a[0].updates.length, 2)
assert.equal(b[0].updates[0], a[0].updates[0])
assert.equal(b[1].updates.length, 0)
paint(left,1,1)
assert.deepEqual(a.at(-1).releases, [2,1])
assert.deepEqual(b.at(-1).releases, [2,1])
assets.forget(left)
multi.releaseScene(1)
paint(right,2)
assert.equal(b.at(-1).updates.length, 2)

// Drive the host before and after a worker accepts a frame. Indexed scenes
// exercise the regular input path without importing programmable passes.
let animate, accept, sample, now = 0
const noop = () => {}
const owner = new EventTarget()
const sceneHost = {
  style: {}, dataset: {}, ownerDocument: { defaultView: owner },
  append: noop, closest: () => null, setPointerCapture: noop,
  clientWidth: 100, clientHeight: 80,
  getBoundingClientRect: () => ({ left: 10, top: 5, width: 100, height: 80 }),
}
Object.assign(globalThis, {
  document: { createElement: () => ({ style: {}, getContext: () => ({}) }) },
  devicePixelRatio: 1,
  requestAnimationFrame: fn => { animate = fn; return 1 },
  cancelAnimationFrame: noop,
})
const surface = thunder(sceneHost, null, (...args) => { sample = args; return accept })
function tick(ready = true) {
  accept = ready
  animate(now += 16)
  return sample
}
function key(name, down, options = {}) {
  let consumed = false
  const type = down ? 'keydown' : 'keyup'
  sceneHost['on' + type]({ type, target: sceneHost, key: name, preventDefault() { consumed = true },
    stopPropagation: noop, ...options })
  return consumed
}
assert.equal(sceneHost.tabIndex, 0)
assert.equal(sceneHost.oncontextmenu, undefined)
assert.equal(sceneHost.onwheel, undefined)
for (const name of ['Tab', 'Escape', 'Enter', 'F10', 'x']) assert(!key(name, true))
for (const options of [{ctrlKey: true}, {metaKey: true}, {altKey: true}, {isComposing: true},
                       {defaultPrevented: true}, {target: {}}]) {
  assert(!key('r', true, options))
  assert(!key('r', false))
}
assert.equal(tick()[7], 0)
for (const [index, name] of ['ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown', ' ',
    'w', 'A', 's', 'd', 'q', 'E', 'Shift', 'o', 'l', 'g', 'R', 'n'].entries()) {
  assert.equal(key(name, true), name !== 'Shift')
  key(name, false)
  assert.equal(tick()[7], 1 << index)
  assert.equal(tick()[7], 0)
}
const point = { clientX: 35, clientY: 25, button: 0, pointerId: 1 }
// A modifier held before focus has no keydown. Keep it with the first tap
// across backpressure without leaving a synthetic Shift stuck on the scene.
sceneHost.onpointerdown({ ...point, shiftKey: true })
sceneHost.onpointerup(point)
assert.deepEqual(tick(false).slice(4, 8), [1, -.5, .5, 2048])
assert.deepEqual(tick().slice(4, 8), [1, -.5, .5, 2048])
assert.equal(tick()[7], 0)
// A late modifier applies to subsequent drag samples only.
sceneHost.onpointerdown({ ...point, shiftKey: false })
key('Shift', true)
assert.equal(tick()[7], 0)
assert.equal(tick()[7], 2048)
key('Shift', false)
sceneHost.onpointerup(point)
assert.equal(tick()[7], 0)
sceneHost.onpointerdown(point)
sceneHost.onpointerup({ ...point, type: 'pointerup' })
sceneHost.onlostpointercapture({ ...point, type: 'lostpointercapture' })
sceneHost.onpointermove({ ...point, clientX: 85, clientY: 65 })
key('R', true)
key('r', false)
key('w', true)
const tapped = [1, -.5, .5, 32768 | 32]
assert.deepEqual(tick(false).slice(4, 8), tapped)
assert.deepEqual(tick().slice(4, 8), tapped)
assert.deepEqual(tick().slice(4, 8), [0, .5, -.5, 32])
key('w', true, {repeat: true})
key('w', false, {ctrlKey: true})
assert.equal(tick()[7], 0)
sceneHost.onpointerdown(point)
sceneHost.onpointerup({ type: 'pointerup', pointerId: 2 })
sceneHost.onpointermove({ ...point, clientX: 40 })
assert.deepEqual(tick().slice(2, 5), [5, 0, 1])
sceneHost.onpointercancel({ ...point, type: 'pointercancel' })
assert.equal(tick()[4], 0)
sceneHost.onpointerdown(point)
sceneHost.onpointercancel(point)
assert.equal(tick()[4], 0)
for (const reset of [sceneHost.onblur, () => owner.dispatchEvent(new Event('blur')),
    () => { sceneHost.clientWidth = 0; tick(); sceneHost.clientWidth = 100 }]) {
  sceneHost.onpointerdown(point)
  sceneHost.onpointermove({ ...point, clientX: 52 })
  key('a', true)
  reset()
  assert.deepEqual(tick().slice(2, 5), [0, 0, 0])
  assert.equal(sample[7], 0)
}
// A click-through panel still renders. Its parent can still suspend it.
sceneHost.onpointerdown(point)
key('r', true)
sceneHost.closest = selector => selector === '[inert]'
const active = sample
const through = tick()
assert.notEqual(through, active)
assert.deepEqual(through.slice(2, 5), [0, 0, 0])
assert.equal(through[7], 0)
sceneHost.closest = () => true
assert.equal(tick(), through)
sceneHost.closest = () => null
assert.notEqual(tick(), through)
surface.dispose()
assert.equal(sceneHost.onkeydown, null)
const idle = { style: {}, dataset: {}, append: noop }
thunder(idle, null, null).dispose()
assert.equal(idle.tabIndex, undefined)
assert.equal(idle.onkeydown, undefined)
console.log('Thunder regular-scene key masks, short taps, stalled frames, focus and cancellation passed')

// Drive a programmable scene with a deterministic GPU stall. A resize would
// clear the last capturable frame, so defer it along with the input sample.
const events = []
let sync = 0, waitResult
const gl = {
  LINK_STATUS: 1, ACTIVE_UNIFORMS: 2, FRAMEBUFFER_COMPLETE: 3, TEXTURE_3D: 4,
  SYNC_GPU_COMMANDS_COMPLETE: 5, TIMEOUT_EXPIRED: 6, CONDITION_SATISFIED: 7,
  disable: noop, createFramebuffer: noop, deleteFramebuffer: noop,
  createProgram: noop, createShader: noop, shaderSource: noop, compileShader: noop,
  attachShader: noop, deleteShader: noop, linkProgram: noop, deleteProgram: noop,
  getProgramParameter: (_, param) => param === gl.LINK_STATUS ? true : 0,
  useProgram: noop, viewport: noop, bindFramebuffer: noop,
  checkFramebufferStatus: () => gl.FRAMEBUFFER_COMPLETE,
  drawArrays: () => events.push('draw'),
  fenceSync(condition, flags) {
    assert.equal(condition, gl.SYNC_GPU_COMMANDS_COMPLETE)
    assert.equal(flags, 0)
    events.push('fence')
    return ++sync
  },
  flush: () => events.push('flush'),
  clientWaitSync(id, flags, timeout) {
    assert.deepEqual([id, flags, timeout], [1, 0, 0])
    events.push('poll')
    return waitResult
  },
  deleteSync: id => events.push('delete ' + id),
}
const canvas = { style: {}, getContext: () => gl }
document.createElement = () => canvas
const passes = thunder(sceneHost, null, (...args) => { sample = args; return true }, true)
const firstSample = tick()
const setup = { op: 0, slot: 0, data: 'void main() {}' }
passes.draw({ passes: [setup] })
assert.deepEqual(events, [])
const draw = { op: 4, slot: 0, args: [-1] }
passes.draw({ passes: [draw, draw] })
assert.deepEqual(events.splice(0), ['draw', 'draw', 'fence', 'flush'])
// A setup-only submission must leave the outstanding draw fence intact.
passes.draw({ passes: [setup] })
assert.deepEqual(events, [])
sceneHost.onpointerdown(point)
sceneHost.onpointerup(point)
sceneHost.clientWidth = 120
waitResult = gl.TIMEOUT_EXPIRED
assert.equal(tick(), firstSample)
assert.equal(canvas.width, 100)
assert.deepEqual(events.splice(0), ['poll'])
waitResult = gl.CONDITION_SATISFIED
const resumed = tick()
assert.equal(resumed[0], .032)
assert.deepEqual(resumed.slice(4, 7), [1, -.5, .5])
assert.equal(canvas.width, 120)
assert.deepEqual(events.splice(0), ['poll', 'delete 1'])
assert.equal(tick()[4], 0)
passes.draw({ passes: [draw] })
passes.dispose()
assert.deepEqual(events, ['draw', 'fence', 'flush', 'delete 2'])
console.log('Thunder WebGL fence backpressure, deferred resize, input and disposal passed')
