// Compile the portable template and exercise the real browser guest and CPU renderer.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from '../package/src/browser/hop/compiler.js'
import { launch } from '../package/src/browser/hop/guest.js'
import { indexedCPU } from '../package/src/browser/hop/indexed-renderer.js'

const files = (root, names) => Object.fromEntries(names.map(name =>
  [name, readFileSync(new URL(root + name, import.meta.url), 'utf8')]))
const sdk = files('../package/src/sdks/hop/', ['index.ts', 'thumper.ts', 'thunder.ts'])
const code = files('./spark-odin-jelly-bunny-wgpu/', ['main.ts', 'artwork.ts'])
const app = launch(await WebAssembly.compile(await compile(code, sdk, undefined, { optimize: true })))
app('start')

const canvas = { width: 720, height: 480 }
let pixels
const renderer = indexedCPU({
  createImageData: (width, height) => ({ width, height, data: new Uint8ClampedArray(width*height*4) }),
  putImageData: image => { pixels = image.data },
}, canvas)
const frame = (down = 0, x = 0, y = 0, keys = 0, reduced = 1) => app('frame',
  [1/60, canvas.width/canvas.height, 0, 0, down, x, y, keys, canvas.width, canvas.height, reduced]
).find(c => c.kind === 'frame').value
const first = frame()
const meshes = new Map(first.updates.filter(u => u.vertices).map(u => [u.id, u]))
const closed = new Set()
for (const [id, { vertices, elements }] of meshes) {
  // The backdrop and the contact shadows are open planes.
  if (vertices.length/11 - elements.length/6 !== 2) continue
  const winding = new Set()
  for (let i = 0; i < elements.length; i += 3) {
    for (let j = 0; j < 3; j++) {
      const a = elements[i+j], b = elements[i+(j+1)%3]
      assert.ok(a !== b && !winding.has(a*65536+b))
      winding.add(a*65536+b)
    }
  }
  for (const key of winding) assert.ok(winding.has((key%65536)*65536 + Math.floor(key/65536)))
  let back = 0, front = 0
  for (let i = 0; i < vertices.length; i += 11) {
    back = Math.min(back, vertices[i+2])
    front = Math.max(front, vertices[i+2])
    assert.ok(Math.abs(Math.hypot(...vertices.subarray(i+6,i+9))-1) < 1e-5)
  }
  assert.ok(front > 5 && back < -5, 'a rounded volume on both sides')
  closed.add(id)
}
assert.ok(closed.size >= 10, 'closed body, ears, feet, tail, eyes and sparks')

function bounds({ draws }) {
  let left = Infinity, right = -Infinity, top = -Infinity, bottom = Infinity
  for (let i = 0; i < draws.length; i += 48) {
    if (!closed.has(draws[i+44])) continue
    const { vertices } = meshes.get(draws[i+44])
    for (let p = 0; p < vertices.length; p += 11) {
      const x = vertices[p], y = vertices[p+1], z = vertices[p+2]
      const u = x*draws[i] + y*draws[i+4] + z*draws[i+8] + draws[i+12]
      const v = x*draws[i+1] + y*draws[i+5] + z*draws[i+9] + draws[i+13]
      left = Math.min(left, u)
      right = Math.max(right, u)
      top = Math.max(top, v)
      bottom = Math.min(bottom, v)
    }
  }
  return { left, right, top, bottom, height: top-bottom, width: right-left }
}

const start = bounds(first)
renderer.draw(first)
const profile = pixels.slice()
assert.equal(frame().updates.length, 0)
assert.deepEqual(frame().draws, first.draws, 'idle respects reduced motion')
assert.notDeepEqual(frame(0,0,0,0,0).draws, first.draws)
app('reset')
frame(1,-.9,.9)
const turn = frame(1,-.53,.9)
renderer.draw(turn)
assert.notDeepEqual(pixels, profile)
assert.ok(bounds(turn).width < start.width*.6, 'drag the sky for a view down the snout')
assert.deepEqual(frame().draws, turn.draws)

const jumpHeight = () => {
  app('jump')
  for (let i = 0; i < 12; i++) frame()
  return bounds(frame()).bottom-start.bottom
}
app('reset')
const earth = jumpHeight()
app('reset')
app('moon')
assert.ok(jumpHeight() > earth && earth > .15)
app('reset')
assert.ok(bounds(frame(0,0,0,16)).bottom > start.bottom)
app('soften')
for (let i = 0; i < 240; i++) frame()
assert.ok(Math.abs(bounds(frame()).height - start.height) < .001)

for (const [width, height] of [[1120,620], [300,410], [370,686]]) {
  Object.assign(canvas, { width, height })
  app('reset')
  const initial = frame()
  renderer.draw(initial)
  const { left, right, top, bottom } = bounds(initial)
  assert.ok(left > -1 && right < 1 && top < 1 && bottom > -1)
  assert.ok(top-bottom > 1 || right-left > 1.3)
  frame(1,(left+right)/2,(bottom+top)/2)
  const drag = bounds(frame(1,.1,.6))
  assert.ok(drag.left > left && drag.bottom > bottom)
  const heights = []
  for (let t = 0; t < 300; t++) {
    const f = frame()
    assert.equal(f.updates.length, 0)
    const b = bounds(f)
    heights.push(b.height)
    assert.ok(Math.max(-b.left, b.right, b.top, -b.bottom) < 1, 'keep the throw in view')
  }
  assert.ok(Math.min(...heights) < (top-bottom)*.9 && Math.max(...heights) > (top-bottom)*1.05)
  assert.ok(Math.abs(bounds(frame()).bottom-bottom) < .001, 'landed after throw')
  app('reset')
  assert.deepEqual(frame().draws, initial.draws)
}
console.log('Jelly Bunny closed meshes, CPU rendering, motion, rotation, throwing, jumping, gravity and reset passed')
