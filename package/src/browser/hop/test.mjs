import { readFileSync } from 'node:fs'
import { strict as assert } from 'node:assert'
import { compile } from './compiler.js'
import { launch } from './guest.js'
import { surface } from '../gpu-ui/surface.js'

const read = (path, encoding) =>
  readFileSync(new URL(path, import.meta.url), encoding)
const starter = (name) => read('../../sdks/hop/starter/' + name, 'utf8')
const sdk = Object.fromEntries(['index.ts','thumper.ts','thunder.ts'].map(n => [n,read('../../sdks/hop/'+n,'utf8')]))
const source = starter('main.ts')
const app = async (code) =>
  launch(await WebAssembly.compile(await compile({'main.ts':code,'cube.ts':starter('cube.ts')},sdk)))
await assert.rejects(app(source + '\nlet oops = ;'), /main.ts/)
const invoke = await app(source)
const commands = invoke('start')
assert.match(source, /from "electrobun"/)
assert.deepEqual(
  commands.map((c) => c.kind),
  ['window', 'size', 'tray', 'menu', 'signal', 'signal', 'menu', 'signal'],
)
const [, , , toggle, , themeLabel, reset] = commands
assert.equal(toggle.value.handler, 'toggleDark')
assert.equal(reset.value.handler, 'reset')
assert.deepEqual(themeLabel, {kind: 'signal', name: 'theme', value: 'Dark mode'})
const assets = '../../ui-core/zig-out/browser/'
let uploads = 0,
  clicked = 0
const { ui, copy } = surface(
  await WebAssembly.compile(read(assets + 'ui.wasm')),
  read(assets + 'Roboto-Subset.ttf'),
  (id) => (clicked = id),
  () => uploads++,
)
const setText = await app('import { text } from "electrobun"; export function start(): void { text("message", "Hello 🐇") }')
assert.deepEqual(setText('start'), [{kind:'signal', name:'message', value:'Hello 🐇'}])
const message = ui.textValue(...copy('message'), ...copy('Hello 🐇'))
assert.ok(message)
assert.equal(message, ui.textValue(...copy('message'), ...copy('')))
const signal = ui.number(...copy('count'), 0)
const theme = ui.number(...copy('dark'), 0)
assert.equal(toggle.value.checked, false)
const label = ui.textValue(...copy(themeLabel.name), ...copy(themeLabel.value))
assert.ok(label)
assert.ok(signal)
assert.ok(ui.handler(...copy('bump'), 7))
assert.ok(ui.handler(...copy('reset'), 8))
assert.ok(ui.handler(...copy('toggleDark'), 9))
assert.ok(
  ui.mount(...copy(starter('view.html')), ...copy(starter('style.css'))),
)
const draw = () => ui.draw(400, 300, 1)
assert.ok(draw() > 0 && uploads > 0)
function pixels() {
  const ptr = ui.frame(400, 300, 1)
  assert.ok(ptr)
  return new Uint8Array(ui.memory.buffer, ptr, 400 * 300 * 4).slice()
}
pixels()
for (let y = 0; y < 300 && !clicked; y += 5) {
  ui.input(1, 60, y)
  ui.input(2, 60, y)
}
assert.equal(clicked, 7)
const [update] = invoke('bump')
assert.equal(update.value, 1)
ui.input(3, 0, 0)
ui.input(7, 0, 0)
const before = pixels()
ui.set(signal, update.value)
const after = pixels()
assert.ok(before.some((byte, i) => byte !== after[i]))
const [item, dark, toLight] = invoke(toggle.value.handler)
assert.equal(item.value.checked, true)
assert.equal(toLight.value, 'Light mode')
assert.equal(ui.textValue(...copy(toLight.name), ...copy(toLight.value)), label)
ui.set(theme, dark.value)
const night = pixels()
assert.ok(night[0] < 60 && night[night.length - 4] < 60)
assert.ok(draw() > 0)
const [unchecked, light, toDark] = invoke(item.value.handler)
assert.equal(unchecked.value.checked, false)
assert.deepEqual(toDark, themeLabel)
assert.equal(ui.textValue(...copy(toDark.name), ...copy(toDark.value)), label)
ui.set(theme, light.value)
assert.ok(pixels().every((v, i) => v === after[i]))
assert.equal(invoke('bump')[0].value, 2)
assert.equal(invoke(reset.value.handler)[0].value, 0)
clicked = 0
ui.focusNode(0)
ui.input(4, 0, 0)
ui.input(5, 0, 0)
ui.input(6, 0, 0)
assert.equal(clicked, 7)
ui.input(4, 0, 0)
ui.input(5, 0, 0)
ui.input(6, 0, 0)
assert.equal(clicked, 8)
assert.ok(ui.draw(800, 600, 2) > 0)
const edited = await app(source.replace('+= 1', '+= 5'))
edited('start')
assert.equal(edited('bump')[0].value, 5)
console.log(
  'Starter compile, bad save, click, redraw, resize and edited relaunch passed',
)

const reader = surface(
  await WebAssembly.compile(read(assets + 'ui.wasm')),
  read(assets + 'Roboto-Subset.ttf'),
  () => assert.fail('Unexpected app callback'),
  () => {},
)
assert.ok(
  reader.ui.document(
    ...reader.copy(
      '<body><a data-link="7">Open page</a>' +
        '<p>More</p>'.repeat(32) +
        '</body>',
    ),
    ...reader.copy('html { height:100vh; overflow:auto; }'),
  ),
)
const frame = () => {
  const pointer = reader.ui.frame(320, 200, 1)
  return Buffer.from(
    new Uint8Array(reader.ui.memory.buffer, pointer, 320 * 200 * 4),
  )
}
const first = frame()
let hit = false
for (let y = 0; y < 100; y += 3)
  for (let x = 0; x < 200; x += 5) if (reader.ui.linkAt(x, y) === 7) hit = true
assert.ok(hit)
reader.ui.scroll(130)
assert.ok(!frame().equals(first))
console.log('Independent document, link hit testing and scroll passed')

// Layout bounds share the GPU UI coordinate space even on a Retina canvas.
for (const [w, h, s, hintHeight, stacked] of [
  [300, 216, 1, 30, false],
  [650, 442, 2, 50, false],
  [400, 600, 2, 30, true],
]) {
  ui.draw(w * s, h * s, s)
  const rect = (tag) => {
    const id = ui.findView(...copy(tag))
    assert.ok(id)
    const p = ui.viewBounds(id)
    assert.ok(p)
    return [...new Float32Array(ui.memory.buffer, p, 4)]
  }
  const [x, y, width, height] = rect('gpuview')
  const [left, top, ww, wh] = rect('webview')
  assert.ok(width > 100 && height > 100 && left + ww <= w && top + wh <= h)
  assert.equal(height + hintHeight, wh)
  if (stacked) {
    assert.ok(x === left && width === ww && top > y + height + hintHeight)
  } else {
    assert.ok(y === top && ww > width && left > x + width)
  }
}

// The starter uses retained indexed geometry. Motion changes the transforms
// without sending another copy of the meshes. Arrow keys work in reduced motion.
function cubeFrame(pressed = 0, dx = 0, keys = 0, reduced = 0) {
  const [command] = invoke('frame', [1/60, 1, dx, 0, pressed, 0, 0, keys, 320, 240, reduced])
  assert.equal(command.kind, 'frame')
  return command.value
}
const stopped = cubeFrame(0, 0, 0, 1)
assert.ok(stopped.updates.some(update => update.vertices?.length))
assert.ok(stopped.draws.length)
assert.deepEqual(cubeFrame(0, 0, 0, 1).draws, stopped.draws)
const keyed = cubeFrame(0, 0, 1, 1)
assert.notDeepEqual(keyed.draws, stopped.draws)
const spinning = cubeFrame()
assert.equal(spinning.updates.length, 0)
assert.notDeepEqual(spinning.draws, keyed.draws)
assert.deepEqual(cubeFrame(1).draws, spinning.draws)
assert.notDeepEqual(cubeFrame(1, 3).draws, spinning.draws)

// Keep a simple convex box for the immediate-mode triangle and Canvas tests.
// Its visible face count is well defined, unlike the beveled starter scene.
const box = await WebAssembly.compile(await compile(`
import * as THREE from "electrobun/thumper"
const scene = new THREE.Scene()
const camera = new THREE.PerspectiveCamera(45, 1, 0.1, 100)
const renderer = new THREE.Renderer()
const cube = new THREE.Mesh(new THREE.BoxGeometry(1, 1, 1))
export function start(): void {
  scene.background = 0x251e45
  cube.rotation.set(0.48, 0.65, 0)
  scene.add(cube)
}
export function frame(dt: f32, aspect: f32, dx: f32, dy: f32, pressed: i32): void {
  camera.aspect = aspect
  camera.position.z = 0.8 + 2.05 / Mathf.min(1, aspect)
  cube.rotation.x += dy * 0.015
  cube.rotation.y += dx * 0.015
  if (!pressed) cube.rotation.y += 0.48 * dt
  renderer.render(scene, camera)
}
`, sdk))
// Sweep past edge-on views. A convex box exposes at most three faces.
const rotate = launch(box)
rotate('start')
for (let i=0; i<360; i++) {
  const [{value: a}] = rotate('frame',[1/60,1,3,1,1])
  assert.ok(a.length >= 3*21 && a.length <= 7*21)
  for (let j=21;j<a.length;j+=21) {
    const x = k => a[j+k*7]/a[j+k*7+3]
    const y = k => a[j+k*7+1]/a[j+k*7+3]
    assert.ok((x(1)-x(0))*(y(2)-y(0)) > (x(2)-x(0))*(y(1)-y(0)))
  }
}
console.log('360 drag positions passed without hidden faces')
const { thunder } = await import('./thunder.js')
let animate, cancelled
const points = []
const noop = () => {}
const ctx = {
  clearRect: () => (points.length = 0),
  beginPath: noop,
  lineTo: (x, y) => points.push(x, y),
  closePath: noop,
  fill: noop,
  stroke: noop,
}
Object.assign(globalThis, {
  document: { createElement: () => ({ style: {}, getContext: () => ctx }) },
  devicePixelRatio: 2,
  requestAnimationFrame: (fn) => {
    animate = fn
    return 7
  },
  cancelAnimationFrame: (id) => (cancelled = id),
})
const host = {
  style: {},
  dataset: {},
  append: noop,
  setAttribute: noop,
  closest: () => null,
  clientWidth: 220,
  clientHeight: 300,
  setPointerCapture: noop,
}
const canvasBox = launch(box)
canvasBox('start')
const output = thunder(host, null, (...args) => {
  const [command] = canvasBox('frame',args)
  assert.equal(command.kind,'frame')
  output.draw(command.value)
  return true
})
const dispose = output.dispose
animate(0)
const initial = points.slice()
assert.equal(initial.length, 42)
animate(30)
assert.notDeepEqual(points, initial)
const dragStart = points.slice()
const start = {
  clientX: 55,
  clientY: 60,
  button: 0,
  timeStamp: 30,
  pointerId: 1,
}
host.onpointerdown(start)
animate(60)
assert.deepEqual(points, dragStart)
host.onpointermove({ ...start, clientX: 120, clientY: 42, timeStamp: 60 })
animate(80)
assert.notDeepEqual(points, dragStart)
host.onpointerup()
dispose()
assert.equal(cancelled, 7)
console.log('Surface sizes, cube spin, drag, release and disposal passed')

// Imported project files, SDK isolation, and the frame boundary.
const nested = await compile({
  'main.ts': 'export { run } from "./lib/test"',
  'lib/test.ts': 'export function run(): i32 {return 7}'
},sdk)
assert.equal((await WebAssembly.instantiate(nested)).instance.exports.run(),7)
await assert.rejects(compile({'node_modules/electrobun/thunder.ts':'', 'main.ts':''},sdk),/Invalid source path/)
for (const expr of ['0,1','1,3','0,49155','-4,3']) {
  const bad = await app('@external("hop","submit") declare function submit(p:i32,n:i32):void; export function frame():void { submit('+expr+') }')
  assert.throws(() => bad('frame', []))
}
console.log('Nested sources and rejected Thunder submissions passed')

{
  const { ui, copy } = surface(
    await WebAssembly.compile(read(assets + 'ui.wasm')), read(assets + 'Roboto-Subset.ttf'),
    () => {}, () => {},
  )
  assert.ok(ui.mount(...copy('<input id="field" placeholder="Type">'), ...copy('input{width:260px;height:80px}')))
  assert.ok(ui.frame(320, 160, 1))
  ui.input(1, 30, 30)
  ui.input(2, 30, 30)
  assert.ok(ui.editKey(...copy('rabbit🐇'), 0, 0, 1))
  const ptr = ui.alloc(8192)
  const length = ui.fieldValue(...copy('field'), ptr, 8192)
  const bytes = new Uint8Array(ui.memory.buffer, ptr, length).slice()
  assert.equal(new TextDecoder().decode(bytes), 'rabbit🐇')
  const handler = await app(`
    import { text, value, setValue } from 'electrobun'
    export function start(): void {
      text('result', value('field'))
      setValue('field', '')
    }
  `)
  assert.deepEqual(handler('start', undefined, new Map([['field', bytes]])), [
    {kind:'signal', name:'result', value:'rabbit🐇'}, {kind:'setValue', name:'field', value:''},
  ])
  ui.setField(...copy('field'), ...copy(''))
  assert.equal(ui.fieldValue(...copy('field'), ptr, 8192), 0)
  console.log('UTF-8 input, guest field reads and programmatic reset passed')
}
