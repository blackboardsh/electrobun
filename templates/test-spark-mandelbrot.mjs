// Feed the browser's real Thunder pointer and keyboard samples into the Wasm guest.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from '../package/src/browser/hop/compiler.js'
import { launch } from '../package/src/browser/hop/guest.js'
import { thunder } from '../package/src/browser/hop/thunder.js'

const read = path => readFileSync(new URL(path, import.meta.url), 'utf8')
const sdk = Object.fromEntries(['index.ts','thumper.ts','thunder.ts'].map(file =>
  [file, read('../package/src/sdks/hop/' + file)]))
const source = read('./spark-zig-wgpu/main.ts') + `
  export function inspect(): void {
    signal("x", centerX)
    signal("y", centerY)
    signal("scale", scale)
  }
`
const binary = await compile({'main.ts': source}, sdk, undefined, { optimize: true })
const guest = launch(await WebAssembly.compile(binary))
guest('start')
const view = () => Object.fromEntries(guest('inspect').map(c => [c.name, c.value]))

let animate, frame, pixels, now = 0
const noop = () => {}
Object.assign(globalThis, {
  document: { createElement: () => ({ style: {}, getContext: () => ({}) }) },
  devicePixelRatio: 2,
  requestAnimationFrame: fn => { animate = fn; return 1 },
  cancelAnimationFrame: noop,
})
const width = 975, height = 600, left = 18, top = 68
const host = {
  style: {}, dataset: {}, append: noop, closest: () => null, setPointerCapture: noop,
  clientWidth: width, clientHeight: height,
  getBoundingClientRect: () => ({ left, top, width, height }),
}
const surface = thunder(host, null, (...args) => {
  frame = guest('frame', args).find(c => c.kind === 'frame').value
  pixels = frame.updates.find(u => u.pixels)?.pixels ?? pixels
  return true
})
const tick = () => animate(now += 16)
function settle() {
  for (let i = 0; i < 16; i++) {
    tick()
    if (!frame.updates.length) return pixels
  }
  assert.fail('Idle scene should finish refinement and reuse the texture')
}
const point = { pointerId: 1, button: 0, clientX: left + width * .625, clientY: top + height * .25 }
const move = (dx,dy) => host.onpointermove({ ...point, clientX: point.clientX+dx, clientY: point.clientY+dy })
const atPoint = ({x,y,scale}) => [x + .125 * width/height * scale, y + .25 * scale]
const near = (a,b) => Math.abs(a-b) < 1e-10
const original = settle(), start = view()
assert.equal(original.length, 1024 * 640 * 4)

// Shift can be held before the scene has focus, with no preceding keydown.
host.onpointerdown({ ...point, shiftKey: true })
tick()
tick()
host.onpointerup(point)
tick()
assert.ok(view().scale > start.scale, 'First Shift+click can zoom out from the initial view')
guest('reset')

host.onpointerdown(point)
tick()
move(1,1)
tick()
assert.deepEqual(view(), start, 'Hold and slight wobble wait for release')
host.onpointerup(point)
tick()
const closer = view()
assert.ok(closer.scale < start.scale)
assert.ok(atPoint(closer).every((n,i) => near(n, atPoint(start)[i])), 'Keep both coordinates under the cursor')
assert.ok(settle().some((value, i) => value !== original[i]))
assert.deepEqual(view(), closer, 'One zoom per click')

// Complete the tap between frames, then move away before the guest can draw.
host.onkeydown({ type: 'keydown', key: 'Shift' })
host.onpointerdown({ ...point, shiftKey: true })
host.onpointerup(point)
host.onkeyup({ type: 'keyup', key: 'Shift' })
move(80,60)
tick()
tick()
assert.deepEqual(view(), start, 'Shift+click reverses the zoom at the original press')
assert.deepEqual(settle(), original)

host.onpointerdown(point)
tick()
move(2,0)
tick()
move(5,0)
tick()
assert.ok(view().x < start.x, 'Small moves accumulate into a drag')
move(30,-15)
host.onpointerup(point)
tick()
assert.equal(view().scale, start.scale, 'No zoom on drag release')
assert.ok(near(view().x, start.x - 30 * start.scale / height))
assert.ok(near(view().y, start.y - 15 * start.scale / height))
const panned = view()
guest('zoom')
assert.deepEqual(view(), { ...panned, scale: closer.scale }, 'Toolbar zoom stays centered')
const beforePalette = settle()
guest('palette')
assert.ok(settle().some((value, i) => value !== beforePalette[i]), 'Palette recolors the image')
guest('reset')
assert.deepEqual(view(), start)
assert.deepEqual(settle(), original)
surface.dispose()
console.log('Mandelbrot click, Shift+click, drag, toolbar and rendered texture passed')
