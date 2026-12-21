// Shared component fixture. Native renders full images, the Wasm instance
// retains its backing store between interactions, including resize and DPI.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { surface } from '../surface.js'

const core = new URL('../../../ui-core/', import.meta.url)
const read = path => readFileSync(new URL(path, core))
const fixture = ext => read('testdata/components/panels.' + ext).toString()
const steps = JSON.parse(fixture('json'))
const kit = process.env.SPARK_BROWSER_OUT
const source = process.argv[2] || (kit && resolve(kit, 'ui.wasm'))
const wasm = new WebAssembly.Module(source ? readFileSync(source) : read('zig-out/browser/ui.wasm'))

test('portable CPU component frames, selection, input, reflow and DPI', () => {
  const {ui, copy} = surface(wasm, read('testdata/fonts/Roboto-Subset.ttf'), () => {}, () => {})
  assert.ok(ui.mount(...copy(fixture('html')), ...copy(fixture('css'))))
  const node = name => ui.findViewById(...copy(name))
  const editor = node('editor'), shell = node('shell')
  assert.ok(editor && shell && editor !== shell)
  ui.setField(...copy('editor'), ...copy(steps[0].editor))
  const value = id => {
    const info = ui.fieldInfo(id)
    assert.ok(info)
    const [ptr, len] = new Uint32Array(ui.memory.buffer, info, 2)
    return new TextDecoder().decode(new Uint8Array(ui.memory.buffer, ptr, len))
  }
  const bounds = id => {
    const ptr = ui.viewBounds(id)
    assert.ok(ptr)
    return Array.from(new Float32Array(ui.memory.buffer, ptr, 4))
  }
  for (const [i, step] of steps.entries()) {
    const {name, width, height, scale, click, select, key, paste, focus} = step
    if (step.shell !== steps[i-1]?.shell)
      assert.ok(ui.setTextViewport(shell, ...copy(step.shell), ...copy('')), name)
    if (click) for (const kind of [0,1,2]) ui.pointerInput(kind, ...click, 0,0,0,0, i+1)
    if (select) assert.ok(ui.setSelectionRange(ui.focusedNode(), ...select), name)
    if (paste) assert.ok(ui.pasteText(...copy(paste)), name)
    if (key) for (const down of [1,0]) ui.patchKey(...copy(key), 0, down)
    const pixels = ui.frame(width * scale, height * scale, scale)
    assert.ok(pixels, name)
    if (focus) assert.equal(ui.focusedNode(), node(focus), name)
    assert.equal(value(editor), step.editor, name)
    assert.equal(value(shell), step.shell, name)
    assert.deepEqual(bounds(editor), [144,0,width-144,height-64], name)
    assert.deepEqual(bounds(shell), [104,height-60,width-104,60], name)
    const image = Buffer.from(ui.memory.buffer, pixels, width * height * scale * scale * 4)
    assert.notEqual(image.readUInt32LE(0), image.readUInt32LE(image.length-4), 'blank ' + name)
    const dir = process.env.ELECTROBUN_UI_SNAPSHOTS
    if (dir) {
      const full = readFileSync(resolve(dir, name + '.rgba'))
      assert.equal(full.length, image.length, name)
      if (!image.equals(full)) {
        let count = 0, max = 0, first
        for (let p = 0; p < image.length; p += 4) {
          if (image.readUInt32LE(p) === full.readUInt32LE(p)) continue
          first ??= [p/4 % (width*scale), Math.floor(p/4/(width*scale))]
          count++
          for (let c = p; c < p+4; c++) max = Math.max(max, Math.abs(image[c] - full[c]))
        }
        assert.fail(name + ': ' + count + ' differing pixels, first at ' + first + ', max delta ' + max)
      }
    }
  }
})
