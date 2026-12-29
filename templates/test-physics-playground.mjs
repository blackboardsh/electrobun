// Run package/src/ui-core/build-browser.sh first. This exercises the real
// template scope, where a signal can overwrite a handler with the same name.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { surface } from '../package/src/browser/gpu-ui/surface.js'
import { compile } from '../package/src/browser/hop/compiler.js'
import { launch } from '../package/src/browser/hop/guest.js'

const read = path => readFileSync(new URL(path, import.meta.url), 'utf8')
const files = (dir, names) => Object.fromEntries(names.map(name => [name, read(dir + name)]))
const sdk = files('../package/src/sdks/hop/', ['index.ts', 'thumper.ts', 'thunder.ts'])
const source = files('./spark-wgpu-threejs/', ['main.ts', 'artwork.ts'])
const html = read('./spark-wgpu-threejs/view.html')
const css = read('./spark-wgpu-threejs/style.css')
const module = await WebAssembly.compile(await compile(source, sdk, undefined, { optimize: true }))
const out = process.env.SPARK_UI_OUT || fileURLToPath(new URL('../package/src/ui-core/zig-out/browser', import.meta.url))
const engine = await WebAssembly.compile(readFileSync(join(out, 'ui.wasm')))
const font = readFileSync(join(out, 'Roboto-Subset.ttf'))

for (const [width, height] of [[920, 640], [390, 844], [320, 568]]) {
  const invoke = launch(module)
  const handlers = [], events = [], signals = new Map()
  const { ui, copy } = surface(engine, font, id => events.push(handlers[id - 1]))
  // Match the browser host's binding order. Calling the export directly
  // would miss a button that no longer dispatches its click.
  for (const [, name] of html.matchAll(/onclick=\{(\w+)\}/g))
    assert.ok(ui.handler(...copy(name), handlers.push(name)))
  function apply(commands) {
    for (const { kind, name, value } of commands) {
      if (kind !== 'signal') continue
      assert.ok(!handlers.includes(name), name + ' would replace a click handler')
      if (typeof value === 'string') assert.ok(ui.textValue(...copy(name), ...copy(value)))
      else if (signals.has(name)) ui.set(signals.get(name), value)
      else signals.set(name, ui.number(...copy(name), value))
    }
  }
  apply(invoke('start'))
  assert.ok(ui.mount(...copy(html), ...copy(css)))
  assert.ok(ui.frame(width, height, 1))
  function bounds(selector) {
    const id = ui.findView(...copy(selector))
    assert.ok(id, 'Missing ' + selector)
    const ptr = ui.viewBounds(id)
    assert.ok(ptr)
    const [x, y, w, h] = new Float32Array(ui.memory.buffer, ptr, 4)
    assert.ok(x >= 0 && y >= 0 && w > 0 && h > 0 && x + w <= width && y + h <= height,
      selector + ' outside the viewport at ' + width)
    return [x, y, w, h]
  }
  const input = (width < 600 && ui.touchInput) || ui.pointerInput || ui.input
  let time = 0
  function press(selector) {
    const [x, y, w, h] = bounds(selector)
    for (const phase of [1, 2]) input(phase, x + w / 2, y + h / 2, 0, 0, 0, 0, ++time / 60)
    assert.equal(events.length, 1, selector + ' must dispatch exactly once')
    apply(invoke(events.shift()))
    assert.ok(ui.frame(width, height, 1))
  }
  const [, , w, h] = bounds('gpuview')
  function averageHeight(frames) {
    let draws
    for (let i = 0; i < frames; i++)
      draws = invoke('frame', [1 / 60, w / h, 0, 0, 0]).find(c => c.kind === 'frame').value.draws
    const heights = []
    // Only the blocks have a texture. Project their centers to screen pixels.
    for (let i = 0; i < draws.length; i += 48)
      if (draws[i + 45]) heights.push((1 + draws[i + 13] / draws[i + 15]) * h / 2)
    assert.equal(heights.length, 12)
    return heights.reduce((sum, value) => sum + value, 0) / heights.length
  }
  // Pause the dispenser so the same twelve blocks are measured throughout.
  for (let i = 0; i < 3; i++) press('button')
  const settled = averageHeight(180)
  press('button[aria-pressed="true"]')
  const floating = averageHeight(90)
  press('button[aria-pressed="false"]')
  const landed = averageHeight(180)
  bounds('button[aria-pressed="true"]')
  assert.ok(floating - settled > Math.min(w, h) * .1, 'blocks should lift off')
  assert.ok(floating - landed > Math.min(w, h) * .1, 'blocks should fall back')
  console.log('Physics Playground', width, '×', height, 'mean block height (px)',
    [settled, floating, landed].map(Math.round))
}
