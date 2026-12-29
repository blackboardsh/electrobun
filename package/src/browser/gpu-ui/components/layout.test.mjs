// Native layout controls exercised through the compiled browser engine.
// No app guest, browser DOM, platform fonts or network required.
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { surface } from '../surface.js'

const file = process.argv[2] ?? (process.env.SPARK_BROWSER_OUT
  ? process.env.SPARK_BROWSER_OUT + '/ui.wasm'
  : new URL('../../../ui-core/zig-out/browser/ui.wasm', import.meta.url))
const wasm = new WebAssembly.Module(readFileSync(file))
const font = readFileSync(new URL('./JetBrainsMono-Regular.ttf', import.meta.url))
const components = readFileSync(new URL('../../../ui-core/src/components/electrobun.css', import.meta.url), 'utf8')

function fixture(markup, css, dispatch = () => {}) {
  const {ui, copy} = surface(wasm, font, dispatch, () => {})
  assert.ok(ui.mount(...copy(markup), ...copy(components + '\nbody{margin:0}\n' + css)))
  const id = name => {
    const node = ui.findViewById(...copy(name))
    assert.ok(node, 'missing #' + name)
    return node
  }
  const content = name => {
    const ptr = ui.viewBounds(id(name))
    assert.ok(ptr, 'missing bounds for #' + name)
    return [...new Float32Array(ui.memory.buffer, ptr, 4)]
  }
  const style = (name, key, value) => ui.styleProperty(id(name), ...copy(key), ...copy(value))
  const frame = (width, height, scale = 1) => {
    const ptr = ui.frame(width * scale, height * scale, scale)
    assert.ok(ptr, 'frame failed')
    return (x, y) => {
      const i = ptr + 4 * (Math.floor(y * scale) * width * scale + Math.floor(x * scale))
      return [...new Uint8Array(ui.memory.buffer, i, 4)]
    }
  }
  return {ui, copy, id, content, style, frame}
}

// Retain the same elements while applying the width update that follows
// a captured pointermove. Each field is a DSP1 uint32 or UTF-8 string.
function patch({ui, copy}, records) {
  const bytes = []
  const word = n => bytes.push(n & 255, n >> 8 & 255, n >> 16 & 255, n >>> 24)
  word(0x31505344)
  word(0)
  word(records.length)
  for (const field of records.flat()) {
    if (typeof field === 'number') word(field)
    else {
      const text = new TextEncoder().encode(field)
      word(text.length)
      bytes.push(...text)
    }
  }
  const packet = new Uint8Array(bytes)
  new DataView(packet.buffer).setUint32(4, packet.byteLength, true)
  assert.ok(ui.applyPatch(...copy(packet)))
}

test('captured divider drag, keyboard resize, clipped pixels, hit tests and responsive cancellation', () => {
  const events = []
  const keys = []
  const app = fixture('', [
    '#window{height:136px;align-items:stretch;gap:0}',
    '#nav{flex:none;width:144px;min-width:80px;max-width:260px;overflow:hidden}',
    '#oversize{width:900px;height:120px;background:#cc0000}',
    '#split{width:6px;flex:none;cursor:col-resize;background:#00aa44}',
    '#split:hover{background:#00ff99}',
    '#panel{container-type:inline-size;overflow:hidden}',
    '#toolbar{height:30px;flex:none;background:#454545}',
    '#action{width:36px;height:30px;background:#224499}',
    '#rows{height:300px;background:#fefefe}',
    '@container(max-width:220px){#action{display:none}}',
    '@media(max-width:320px){#nav,#split{display:none}}',
  ].join('\n'), binding => {
    const e = new Int32Array(ui.memory.buffer, ui.patchEvent(), 12)
    if (binding === keydown) {
      keys.push(new TextDecoder().decode(new Uint8Array(ui.memory.buffer, e[2], e[3])))
      return ui.patchResult(1)
    }
    events.push([binding, e[5], e[6], e[8]])
    ui.patchResult(0)
  })
  const {ui, id, content, frame} = app
  const nodes = [
    ['window', 0, 'eb-app eb-row'], ['nav', 1], ['oversize', 2],
    ['split', 1], ['panel', 1, 'eb-col eb-grow'], ['toolbar', 5],
    ['action', 6], ['list', 5, 'eb-grow eb-scroll'], ['rows', 8],
  ]
  const ops = []
  nodes.forEach(([name, parent, classes], i) => {
    const h = i + 1
    ops.push([1, h, 'div'], [3, h, parent, 0], [6, h, 'id', name])
    if (classes) ops.push([6, h, 'class', classes])
  })
  ops.push([6, 4, 'data-pointer-capture', 'primary'])
  const [down, move, up, cancel, keydown] = [1, 2, 3, 4, 5]
  ops.push([6, 4, 'tabindex', '0'], [6, 4, 'role', 'separator'], [8, 4, 'keydown', keydown])
  for (const [i, name] of ['pointerdown', 'pointermove', 'pointerup', 'pointercancel'].entries()) {
    ops.push([8, 4, name, i + 1])
  }
  patch(app, ops)
  let time = 0
  const pointer = (kind, x, y) => ui.pointerInput(kind, x, y, false, false, false, false, ++time)
  const cursor = () => {
    const raw = new Uint8Array(ui.memory.buffer, ui.cursorName(), 32)
    return new TextDecoder().decode(raw.subarray(0, raw.indexOf(0)))
  }
  const first = frame(480, 136)
  assert.deepEqual(content('panel'), [150, 0, 330, 136])
  assert.deepEqual(content('list'), [150, 38, 330, 98])
  // The red 900px child cannot paint over or steal input from the gutter.
  const grip = id('split')
  assert.deepEqual(first(143, 12), [204, 0, 0, 255])
  assert.deepEqual(first(147, 12), [0, 170, 68, 255])
  assert.deepEqual(first(154, 12), [34, 68, 153, 255])
  assert.equal(ui.hitTest(147, 12), grip)
  assert.equal(ui.hitTest(154, 12), id('action'))
  pointer(0, 147, 12)
  assert.equal(cursor(), 'col-resize')
  assert.deepEqual(frame(480, 136)(147, 12), [0, 255, 153, 255])
  pointer(1, 147, 12)
  assert.deepEqual(events.at(-1), [down, 147, 12, grip])
  pointer(0, 311, 12)
  assert.deepEqual(events.at(-1), [move, 311, 12, grip])
  assert.ok(ui.hasInternalDrag())
  assert.equal(cursor(), 'col-resize')
  patch(app, [[6, 2, 'style', 'width:' + (events.at(-1)[1] - 3) + 'px']])
  const dragged = frame(480, 136)
  assert.deepEqual(content('panel'), [266, 0, 214, 136])
  assert.deepEqual(dragged(147, 12), [204, 0, 0, 255], 'previous divider pixels cleared')
  assert.equal(ui.hitTest(263, 12), grip)
  assert.equal(ui.hitTest(270, 12), id('toolbar'))
  assert.deepEqual(dragged(270, 12), [69, 69, 69, 255])
  pointer(2, 415, 12)
  assert.deepEqual(events.at(-1), [up, 415, 12, grip])
  assert.equal(ui.hasInternalDrag(), 0)

  // Breakpoints and pointer coordinates are in CSS pixels at all scales.
  const wide = frame(544, 136, 2)
  assert.deepEqual(content('panel'), [266, 0, 278, 136])
  assert.equal(ui.hitTest(270, 12), id('action'))
  assert.deepEqual(wide(270, 12), [34, 68, 153, 255])
  pointer(1, 263, 12)
  assert.ok(ui.hasInternalDrag())
  frame(280, 136, 2)
  assert.deepEqual(content('panel'), [0, 0, 280, 136])
  assert.equal(ui.hitTest(4, 12), id('action'))
  assert.equal(events.at(-1)[0], cancel)
  assert.equal(ui.hasInternalDrag(), 0)
  pointer(2, 4, 12)
  assert.equal(events.filter(([b]) => b === up).length, 1)
  frame(480, 136)
  assert.equal(ui.hitTest(263, 12), grip)

  // The host owns the step, the control owns key delivery and focus.
  ui.focusNode(grip)
  assert.equal(ui.patchKey(...app.copy('ArrowLeft'), 0, 1), 1)
  ui.patchKey(...app.copy('ArrowLeft'), 0, 0)
  assert.deepEqual(keys, ['ArrowLeft'])
  patch(app, [[6, 2, 'style', 'width:' + (content('nav')[2] - 12) + 'px']])
  frame(480, 136)
  assert.equal(ui.focusedNode(), grip)
  assert.equal(ui.hitTest(251, 12), grip)
  assert.equal(ui.hitTest(257, 12), id('action'))
  pointer(1, 251, 12)
  assert.ok(ui.hasInternalDrag())
  ui.patchKey(...app.copy('Escape'), 0, 1)
  assert.equal(ui.hasInternalDrag(), 0)
  assert.equal(events.at(-1)[0], cancel)
})

test('asymmetric padding, scaled shrink, cross constraints and reverse auto margins', () => {
  const {content, frame, style} = fixture(
    '<main id="row" class="eb-app eb-row"><div id="a"></div><div id="b"></div></main>',
    '#row{gap:6px;height:100px;align-items:start}#row>div{flex:0 1 200px;min-width:0}' +
    '#a{padding:0 40px;height:120px;max-height:40px}#b{height:20px;min-height:60px}')
  frame(336, 140)
  assert.deepEqual(content('a'), [40, 0, 93.75, 40])
  assert.deepEqual(content('b'), [179.75, 0, 156.25, 60])
  style('row', 'flex-direction', 'row-reverse')
  style('a', 'margin-left', 'auto')
  frame(450, 140)
  assert.deepEqual(content('a'), [290, 0, 120, 40])
  assert.deepEqual(content('b'), [0, 0, 200, 60])
})

test('auto-height scrolling, filtered rows and the difference between 0% and 0px', () => {
  const {ui, id, content, frame, style} = fixture(
    '<main id="dialog" class="eb-app eb-col"><div id="title"></div>' +
    '<div id="list" class="eb-grow eb-scroll"><div id="rows"></div></div></main>',
    '#dialog{gap:10px;max-height:140px}#title{height:40px;flex:none}#rows{height:180px}')
  frame(300, 220)
  assert.deepEqual(content('list'), [0, 50, 300, 90])
  assert.ok(ui.scrollTo(id('list'), 0, 200))
  frame(300, 220)
  assert.deepEqual(content('rows'), [0, -40, 300, 180])
  assert.equal(ui.hitTest(16, 16), id('title'))
  style('rows', 'height', '20px')
  frame(300, 220)
  assert.deepEqual(content('list'), [0, 50, 300, 20])
  assert.deepEqual(content('rows'), [0, 50, 300, 20])
  style('list', 'flex-basis', '0px')
  frame(300, 220)
  assert.equal(content('list')[3], 0)
  style('list', 'flex-basis', '0%')
  frame(300, 220)
  assert.equal(content('list')[3], 20)
  style('dialog', 'min-height', '120px')
  frame(300, 220)
  assert.equal(content('list')[3], 70)
})

test('disabled buttons block mouse, touch and semantic activation through nested labels', () => {
  const calls = []
  const {ui, copy} = surface(wasm, font, id => calls.push(id), () => {})
  for (const [i,name] of ['page','icon','hold'].entries()) assert.ok(ui.handler(...copy(name),i+1))
  const disabled = ui.number(...copy('disabled'),1)
  assert.ok(ui.mount(...copy(`
    <button type="button" disabled={disabled} onclick={page} onlongpress={hold}>
      <span id="icon" onclick={icon}>First page</span>
    </button>
  `), ...copy('body{margin:0}button{width:160px;height:48px;text-align:left}span{display:block;width:80px;height:24px}')))
  assert.ok(ui.frame(240,120,1))
  const icon = ui.findViewById(...copy('icon'))
  assert.equal(ui.hitTest(24,24),icon)
  for (const input of [ui.pointerInput,ui.touchInput]) {
    input(1,24,24,0,0,0,0,1)
    assert.equal(ui.touchHold(1.5,false),-1)
    input(2,24,24,0,0,0,0,1.6)
  }
  ui.semanticAction(icon,0,0,0)
  assert.deepEqual(calls,[])
  ui.set(disabled,0)
  assert.ok(ui.frame(240,120,1))
  ui.touchInput(1,24,24,0,0,0,0,2)
  ui.touchInput(2,24,24,0,0,0,0,2.1)
  assert.deepEqual(calls,[2,1])
})

test('touch holds dispatch once, preserve taps, and yield to a swipe in the same list', () => {
  const calls = []
  const {ui, copy} = surface(wasm, font, id => calls.push(id), () => {})
  for (const [i,name] of ['tap','hold','reload'].entries()) assert.ok(ui.handler(...copy(name),i+1))
  assert.ok(ui.mount(...copy(`
    <div style="height:120px;overflow:auto" data-eb-refresh onrefresh={reload}>
      <button style="width:160px;height:40px" onclick={tap} onlongpress={hold}>Inbox</button>
    </div>
  `), ...copy('body{margin:0}')))
  const touch = (kind, seconds, y=20) => ui.touchInput(kind,30,y,0,0,0,0,seconds)
  assert.ok(ui.frame(260,180,1))
  touch(1,0)
  touch(2,0.4)
  assert.deepEqual(calls,[1])
  touch(1,1)
  assert.equal(ui.touchHold(1,false),500)
  assert.equal(ui.touchHold(1.25,false),250)
  assert.equal(ui.touchHold(1.5,false),0)
  assert.deepEqual(calls,[1,2])
  assert.equal(ui.touchHold(1.6,false),-1)
  touch(0,1.7,100)
  touch(2,1.8,100)
  touch(1,2)
  assert.equal(ui.touchHold(2.2,true),0) // second finger
  touch(2,2.6)
  assert.deepEqual(calls,[1,2])
  touch(1,3)
  touch(0,3.1,100)
  assert.equal(ui.touchHold(3.6,false),-1)
  touch(2,3.7,100)
  assert.deepEqual(calls,[1,2,3])
  // A release can be coalesced before the browser's timer is serviced.
  touch(1,4)
  touch(2,4.6)
  assert.deepEqual(calls,[1,2,3,2])
})

test('Spark template modal handles Tab, Escape, backdrop taps and restoration in the WebAssembly renderer', () => {
  const calls = []
  const {ui, copy} = surface(wasm, font, id => calls.push(id), () => {})
  assert.ok(ui.handler(...copy('close'), 7))
  const hidden = ui.number(...copy('hidden'), 1)
  assert.ok(ui.mount(...copy(`
    <button id="opener">Open</button>
    <div class="eb-overlay" class:hide={hidden} data-eb-modal="dismiss" role="dialog"
         aria-label="Edit" aria-modal="true" tabindex="-1" oncancel={close}>
      <div class="eb-dialog">
        <button id="first">Cancel</button>
        <button id="second" autofocus>Save</button>
      </div>
    </div>
  `), ...copy(components + '\nbody{margin:0}.eb-overlay.hide{display:none}')))
  ui.setFrameTime(0, true)
  const frame = () => assert.ok(ui.frame(360, 300, 1))
  const key = (key, modifiers = 0) => {
    assert.equal(ui.patchKey(...copy(key), modifiers, 1), 3)
    ui.patchKey(...copy(key), modifiers, 0)
  }
  frame()
  const [opener, first, second] = ['opener','first','second'].map(name => ui.findViewById(...copy(name)))
  assert.ok(opener && first && second)
  ui.focusNode(opener)
  ui.set(hidden, 0)
  frame()
  assert.equal(ui.focusedNode(), second)
  key('Tab')
  assert.equal(ui.focusedNode(), first)
  key('Tab', 1)
  assert.equal(ui.focusedNode(), second)
  key('Escape')
  assert.deepEqual(calls, [7])
  // Visibility is explicitly controlled by the host. Leave it open until
  // another tap, just as a form can request confirmation before closing.
  ui.input(1, 4, 4)
  ui.input(2, 4, 4)
  assert.deepEqual(calls, [7, 7])
  ui.set(hidden, 1)
  frame()
  assert.equal(ui.focusedNode(), opener)
  assert.equal(ui.patchKey(...copy('Tab'), 0, 1), 0)
})

test('retained Spark modal delivers the cancel binding and restores the opener after unmount', () => {
  const calls = []
  const app = fixture('', '', binding => calls.push(binding))
  const {ui, id, copy, frame} = app
  patch(app, [[1, 1, 'button'], [3, 1, 0, 0], [6, 1, 'id', 'open']])
  frame(385, 320)
  const opener = id('open')
  ui.focusNode(opener)
  patch(app, [
    [1, 2, 'div'], [3, 2, 0, 0], [6, 2, 'data-eb-modal', 'manual'],
    [6, 2, 'class', 'eb-overlay'], [6, 2, 'tabindex', '-1'], [8, 2, 'cancel', 41],
    [1, 3, 'div'], [3, 3, 2, 0], [6, 3, 'class', 'eb-dialog'],
    [1, 4, 'button'], [3, 4, 3, 0], [6, 4, 'id', 'close'],
  ])
  frame(385, 320)
  assert.equal(ui.focusedNode(), id('close'))
  ui.input(1, 4, 4)
  ui.input(2, 4, 4)
  assert.deepEqual(calls, [])
  assert.equal(ui.editKeyWithModifiers(...copy('Escape'), 0, 0, 0), 1)
  assert.deepEqual(calls, [41])
  patch(app, [[4, 2]])
  frame(385, 320)
  assert.equal(ui.focusedNode(), opener)
})
