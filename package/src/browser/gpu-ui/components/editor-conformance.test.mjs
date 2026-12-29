// SPARK_BROWSER_OUT must contain the built ui.wasm. No host app or guest required.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { test } from 'node:test'
import { surface } from '../surface.js'
import { keyboardModifiers } from './surface.js'

const kit = process.env.SPARK_BROWSER_OUT
const wasm = kit && new WebAssembly.Module(readFileSync(join(kit, 'ui.wasm')))
const font = readFileSync(new URL('./JetBrainsMono-Regular.ttf', import.meta.url))
const decoder = new TextDecoder()

function mount(text, attrs = '') {
  const {ui, copy} = surface(wasm, font, () => {}, () => {})
  ui.addFont(...copy('Code'), ...copy(font))
  assert.ok(ui.mount(
    ...copy('<textarea id="code" data-code-editor wrap="off" ' + attrs + '></textarea><input id="other">'),
    ...copy('body{margin:0}#code{display:block;width:100%;box-sizing:border-box;height:180px;padding:0 0 0 56px;border:0;font-family:Code;font-size:12px;line-height:18px;white-space:pre;overflow:auto}')))
  const id = ui.findView(...copy('#code'))
  const paint = (width = 460, scale = 1) => assert.ok(ui.frame(width, 220, scale))
  const load = value => { assert.ok(ui.loadField(id, ...copy(value))); paint() }
  const key = (name, {shift = false, primary = false, printable = false, committed = false} = {}) =>
    assert.ok(ui.editKey(...copy(name), shift, primary, printable, false, false, committed))
  const undo = () => key('z', {primary:true})
  const read = (p, n) => decoder.decode(new Uint8Array(ui.memory.buffer, p, n))
  const state = () => {
    const [p,n,anchor,caret,top] = new Uint32Array(ui.memory.buffer, ui.fieldInfo(id), 5)
    return {value:read(p,n), anchor, caret, top}
  }
  const selection = () => {
    const info = ui.selectionBytes()
    if (!info) return ''
    try { return read(...new Uint32Array(ui.memory.buffer, info, 2)) }
    finally { ui.clearSelectionBytes() }
  }
  const bounds = () => Array.from(new Float32Array(ui.memory.buffer, ui.viewBounds(id), 4))
  let seconds = 0
  const pointer = (kind, x, y, shift = false) => ui.pointerInput(kind, x, y, shift, false, false, false, ++seconds)
  const click = (x, y, shift) => { pointer(1,x,y,shift); pointer(2,x,y,shift) }
  load(text)
  ui.focusNode(id)
  paint()
  return {ui, copy, id, paint, load, key, undo, state, selection, bounds, pointer, click}
}

test('WASM editor exposes primary then secondary UTF-8 ranges with drag direction intact', {skip:!kit}, () => {
  const {ui, id, key, state} = mount('β\nβ')
  const range = index => {
    const p = ui.editorSelectionAt(id, index)
    assert.ok(p)
    return [...new Uint32Array(ui.memory.buffer, p, 2)]
  }
  assert.ok(ui.setSelectionRange(id, 2, 0))
  assert.deepEqual(range(0), [2, 0])
  assert.equal(ui.editorSelectionAt(id, 1), 0)
  key('d', {primary:true})
  const before = state()
  assert.deepEqual(range(0), [3, 5])
  assert.deepEqual(range(1), [2, 0])
  assert.equal(ui.editorSelectionAt(id, 2), 0)
  assert.equal(ui.editorSelectionAt(0, 0), 0)
  assert.deepEqual(state(), before)
  const locked = mount('secret', 'readonly')
  assert.equal(locked.ui.editorSelectionAt(locked.id, 0), 0)
})

test('WASM editor moves, selects, deletes and indents across CRLF as one line ending', {skip:!kit}, () => {
  const head = '  a🐇', tail = 'β\r\n\r\nend'
  const source = head + '\r\n' + tail
  const {ui, id, copy, key, state, selection, undo, paint, bounds, click} = mount(source)
  const at = Buffer.byteLength(head)
  key('End')
  assert.deepEqual(state(), {value:source, anchor:at, caret:at, top:0})
  key('ArrowRight', {shift:true})
  assert.equal(selection(), '\r\n')
  key('ArrowRight')
  assert.equal(state().caret, at + 2)
  key('Backspace')
  assert.equal(state().value, head + tail)
  undo()
  key('ArrowLeft')
  assert.equal(state().caret, at)
  key('Delete')
  assert.equal(state().value, head + tail)
  undo()
  paint()
  const [x, y] = bounds()
  assert.equal(ui.textDropOffset(id, x + 300, y + 9), at)
  click(x + 300, y + 9)
  assert.equal(state().caret, at)
  key('Enter')
  assert.equal(state().value, head + '\r\n  \r\n' + tail)
  undo()
  ui.pasteText(...copy('雪\nsun\r\nmoon'))
  assert.equal(state().value, head + '雪\r\nsun\r\nmoon\r\n' + tail)
  undo()
  key('β\nπ', {printable:true, committed:true})
  assert.equal(state().value, head + 'β\r\nπ\r\n' + tail)
  undo()
  assert.equal(state().value, source)
})

test('WASM editor distributes paste per selection and resets all history when changing files', {skip:!kit}, () => {
  const source = 'a\r\na\r\nend'
  const {ui, copy, id, load, key, undo, state, selection} = mount(source)
  key('d', {primary:true})
  key('d', {primary:true})
  assert.equal(selection(), 'a\na')
  assert.equal(ui.editorSelectionCount(id), 2)
  ui.pasteText(...copy('α\nβ'))
  assert.equal(state().value, 'α\r\nβ\r\nend')
  undo()
  assert.equal(selection(), 'a\na')
  key('ArrowRight')
  key('Enter')
  assert.equal(state().value, 'a\r\n\r\na\r\n\r\nend')
  undo()
  key('Delete')
  assert.equal(state().value, 'aaend')
  undo()
  key('ArrowRight')
  key('Backspace')
  assert.equal(state().value, 'aaend')
  load('another\nfile')
  assert.equal(ui.editorSelectionCount(id), 1)
  undo()
  key('z', {primary:true, shift:true})
  assert.deepEqual(state(), {value:'another\nfile', anchor:0, caret:0, top:0})
})

test('WASM readonly gutter and reversed drag keep full rows after a resize and scale change', {skip:!kit}, () => {
  const source = 'α🐇\r\n\r\n  two\r\n\tthree\r\nfour'
  const {ui, id, copy, bounds, pointer, click, selection, paint, key, state} =
    mount(source, 'readonly data-line-numbers data-line-number-gap="20" minimap')
  assert.equal(ui.textInputFlags(id), 0)
  const [x, y, width] = bounds()
  const gutter = x - 26
  click(gutter, y + 9)
  assert.equal(selection(), 'α🐇\r\n')
  click(gutter, y + 27)
  assert.equal(selection(), '\r\n')
  pointer(1, gutter, y + 63)
  pointer(0, x + 51, y + 45)
  pointer(2, x + 51, y + 45)
  assert.ok(state().anchor > state().caret)
  assert.equal(selection(), '  two\r\n\tthree\r\n')
  paint(320, 1.5)
  assert.ok(bounds()[2] < width)
  assert.ok(ui.drawLayers(320,220,1.5,8192,8))
  assert.equal(selection(), '  two\r\n\tthree\r\n')
  click(gutter, y + 9)
  click(gutter, y + 81, true)
  assert.equal(selection(), source)
  key('blocked', {printable:true, committed:true})
  ui.pasteText(...copy('blocked'))
  for (const name of ['Backspace','Delete','Enter']) key(name)
  assert.equal(state().value, source)
  assert.equal(selection(), source)
  key('Tab')
  assert.equal(ui.focusedNode(), ui.findView(...copy('#other')))
})

test('WASM page movement preserves the preferred column across a short row', {skip:!kit}, () => {
  const row = 'one two\r\n'
  const source = row.repeat(8) + 'x\r\n' + row.repeat(20)
  const {key, state, paint, selection} = mount(source, 'readonly')
  for (let i = 0; i < 4; i++) key('ArrowRight')
  key('PageDown')
  paint()
  assert.equal(state().caret, 8 * row.length + 1)
  assert.ok(state().top > 0)
  key('PageDown', {shift:true})
  assert.equal(selection(), '\r\n' + row.repeat(7) + 'one ')
  key('PageUp', {shift:true})
  assert.equal(selection(), '')
  key('PageUp')
  paint()
  assert.deepEqual(state(), {value:source, anchor:4, caret:4, top:0})
})

test('WASM host preserves Command, Option and Linux editor accelerators', {skip:!kit}, () => {
  const source = 'alpha beta\r\nsecond'
  const {ui, copy, key, state, selection, undo} = mount(source, 'data-language="ts"')
  const shortcut = (name, modifiers, platform = 'MacIntel') => {
    assert.ok(ui.editKeyWithModifiers(...copy(name), keyboardModifiers(modifiers, platform), false, false))
  }
  shortcut('ArrowRight', {metaKey:true})
  assert.equal(state().caret, 10)
  shortcut('ArrowLeft', {altKey:true, shiftKey:true})
  assert.equal(selection(), 'beta')
  key('ArrowRight')
  shortcut('Backspace', {altKey:true})
  assert.equal(state().value, 'alpha \r\nsecond')
  undo()
  shortcut('Backspace', {metaKey:true})
  assert.equal(state().value, '\r\nsecond')
  undo()
  shortcut('ArrowLeft', {ctrlKey:true, shiftKey:true}, 'Win32')
  assert.equal(selection(), 'beta')
  shortcut('/', {ctrlKey:true}, 'Linux x86_64')
  assert.equal(state().value, '// ' + source)
  assert.equal(selection(), 'beta')
  undo()
  shortcut('ArrowDown', {ctrlKey:true, altKey:true, shiftKey:true}, 'Linux x86_64')
  assert.equal(state().value, 'alpha beta\r\n' + source)
  assert.equal(selection(), 'beta')
  undo()
  assert.deepEqual(state(), {value:source, anchor:10, caret:6, top:0})
})

test('WASM vertical movement after undo uses the restored bytes without an intervening paint', {skip:!kit}, () => {
  const row = '  const answer = 42;\r\n'
  const {key, state, undo, paint} = mount(row.repeat(30))
  key('ArrowRight', {primary:true})
  key('Backspace', {primary:true})
  paint()
  undo()
  key('Home')
  key('PageDown')
  assert.equal(state().caret, 8 * row.length)
})

test('WASM syntax colors change CPU pixels without moving the UTF-8 caret or selection', {skip:!kit}, () => {
  const value = 'const α = 42; // comment\r\n"string"'
  const {ui, id, copy, bounds, selection, state} = mount(value)
  ui.styleProperty(id, ...copy('color'), ...copy('#000000'))
  ui.styleProperty(id, ...copy('background'), ...copy('#ffffff'))
  const offset = Buffer.byteLength('const α')
  assert.ok(ui.setSelectionRange(id, offset, offset))
  // Count colored ink in just the text rows. No exact anti-aliasing,
  // font metrics or platform screenshot baselines are required.
  function ink(language) {
    ui.codeLanguage(id, ...copy(language))
    const p = ui.frame(460, 220, 1)
    assert.ok(p)
    const [left, top] = bounds()
    const rgba = new Uint8Array(ui.memory.buffer, p, 460 * 220 * 4)
    let colored = 0
    for (let y = top; y < top + 36; y++) {
      for (let x = left; x < left + 200; x++) {
        const i = (y * 460 + x) * 4
        if (Math.abs(rgba[i] - rgba[i + 1]) > 30 || Math.abs(rgba[i] - rgba[i + 2]) > 30) colored++
      }
    }
    return colored
  }
  const caret = () => Array.from(new Float32Array(ui.memory.buffer, ui.imeRect(), 4))
  const plain = ink('')
  const before = caret()
  assert.ok(ink('ts') > plain + 40)
  assert.deepEqual(caret(), before)
  assert.equal(state().caret, offset)
  assert.equal(ink(''), plain)
  assert.ok(ui.setSelectionRange(id, offset, offset - Buffer.byteLength('α')))
  ink('ts')
  assert.equal(selection(), 'α')
  ink('')
  assert.equal(selection(), 'α')
})

test('empty code editor clipboard selects whole unique lines for copy and undoable cut', {skip:!kit}, () => {
  const source = 'one\r\n雪🐇\r\nlast'
  const {ui, copy, id, paint, load, key, undo, state, selection, bounds} = mount(source)
  const lines = () => {
    const p = ui.clipboardLines()
    assert.ok(p)
    const [at,n] = new Uint32Array(ui.memory.buffer,p,2)
    const text = decoder.decode(new Uint8Array(ui.memory.buffer,at,n))
    ui.clearSelectionBytes()
    return text
  }
  const cut = () => key('x',{primary:true})
  assert.ok(ui.setSelectionRange(id,8,8))
  assert.equal(selection(),'')
  assert.equal(lines(),'雪🐇\r\n')
  cut()
  assert.equal(state().value,'one\r\nlast')
  undo()
  assert.equal(state().value,source)
  assert.equal(state().caret,8)
  key('End',{primary:true})
  assert.equal(lines(),'last\r\n')
  cut()
  assert.equal(state().value,'one\r\n雪🐇')
  undo()
  key('Home',{primary:true})
  paint()
  const [x,y] = bounds()
  for (let i=0;i<3;i++) ui.pointerInput(i,x+70,y+8,0,0,1,0,i+1)
  assert.equal(ui.editorSelectionCount(id),2)
  assert.equal(lines(),'one\r\n')
  cut()
  assert.equal(state().value,'雪🐇\r\nlast')
  undo()
  assert.equal(ui.editorSelectionCount(id),2)
  key('Escape')
  key('Home',{primary:true})
  for(let i=0;i<2;i++) ui.editKeyWithModifiers(...copy('ArrowDown'),12,false,false)
  assert.equal(ui.editorSelectionCount(id),3)
  assert.equal(lines(),source+'\r\n')
  cut()
  assert.equal(state().value,'')
  undo()
  assert.equal(state().value,source)
  assert.equal(ui.editorSelectionCount(id),3)
  load('line\n')
  key('End',{primary:true})
  assert.equal(lines(),'\n')
  cut()
  assert.equal(state().value,'line')
  undo()
  assert.equal(state().value,'line\n')
  load('only')
  cut()
  assert.equal(state().value,'')
  undo()
  assert.equal(state().value,'only')
  assert.ok(ui.setSelectionRange(id,0,3))
  assert.equal(ui.clipboardLines(),0)
  assert.equal(selection(),'onl')
  ui.focusNode(ui.findView(...copy('#other')))
  assert.equal(ui.clipboardLines(),0)
  for (const attrs of ['readonly','data-private','markdown="visual"','aria-disabled="true"']) {
    const blocked = mount('secret',attrs)
    assert.equal(blocked.ui.clipboardLines(),0)
    blocked.key('x',{primary:true})
    assert.equal(blocked.state().value,'secret')
  }
})

test('Ctrl/Cmd+L expands complete rows and Ctrl/Cmd+Shift+K deletes merged rows in one step', {skip:!kit}, () => {
  const source = 'one\r\n雪🐇\r\nlast'
  const {ui, copy, id, paint, key, undo, state, selection, load} = mount(source)
  const expand = () => ui.editKeyWithModifiers(...copy('l'),8,false,false)
  const remove = () => key('K',{shift:true,primary:true})
  assert.ok(ui.setSelectionRange(id,1,1))
  expand()
  assert.equal(selection(),'one\r\n')
  expand()
  assert.equal(selection(),'one\r\n雪🐇\r\n')
  remove()
  assert.equal(state().value,'last')
  undo()
  assert.equal(state().value,source)
  assert.equal(selection(),'one\r\n雪🐇\r\n')
  assert.ok(ui.setSelectionRange(id,8,8))
  remove()
  assert.equal(state().value,'one\r\nlast')
  assert.equal(state().caret,6)
  undo()
  assert.equal(state().caret,8)
  paint()
  ui.editKeyWithModifiers(...copy('ArrowDown'),12,false,false)
  assert.equal(ui.editorSelectionCount(id),2)
  remove()
  assert.equal(state().value,'one')
  assert.equal(state().caret,1)
  undo()
  assert.equal(ui.editorSelectionCount(id),2)
  assert.equal(state().value,source)
  load('cat cat\nkeep\ncat\nend')
  key('d',{primary:true})
  key('L',{primary:true,shift:true})
  assert.equal(ui.editorSelectionCount(id),3)
  expand()
  assert.equal(ui.editorSelectionCount(id),2)
  remove()
  assert.equal(state().value,'keep\nend')
  undo()
  assert.equal(state().value,'cat cat\nkeep\ncat\nend')
  const blocked=mount('immutable','readonly')
  blocked.key('K',{shift:true,primary:true})
  assert.equal(blocked.state().value,'immutable')
})

test('editor overview uses pane width, keeps a separate full-file rail and scrolls the last line to the top', {skip:!kit}, () => {
  const {ui,copy} = surface(wasm, font, () => {}, () => {})
  ui.addFont(...copy('Code'), ...copy(font))
  assert.ok(ui.mount(
    ...copy('<textarea id="code" data-code-editor data-editor-overview data-line-numbers minimap="true" wrap="off"></textarea>'),
    ...copy('body{margin:0}#code{display:block;width:100%;height:762px;box-sizing:border-box;white-space:pre;padding:0 14px 0 62px;border:0;overflow:auto;font-size:12px;line-height:18px;font-family:Code;background:#1b1a21;color:#f1f0f8}')))
  const id = ui.findView(...copy('#code'))
  let clock = 0
  const pointer = (kind,x,y) => ui.pointerInput(kind,x,y,0,0,0,0,++clock)
  const scroll = () => new Uint32Array(ui.memory.buffer, ui.fieldInfo(id), 5)[4]
  for (const [width,map] of [[748,89],[353,41],[1380,120]]) {
    const paint = () => ui.frame(width,762,1)
    const line = 'const count = 1;\n'
    assert.ok(ui.loadField(id,...copy(line.repeat(36))))
    paint()
    assert.deepEqual(Array.from(new Float32Array(ui.memory.buffer,ui.viewBounds(id),4)),[62,0,width-62-map-14,762])
    const bottom = () => {
      pointer(1,width-5,8)
      pointer(0,width-5,758)
      pointer(2,width-5,758)
      paint()
    }
    bottom()
    assert.equal(scroll(),36*18)
    assert.ok(ui.loadField(id,...copy(line.repeat(3600))))
    paint()
    ui.scrollTo(id,0,0)
    paint()
    // Click inside the minimap to move within its local 2px-per-line window.
    pointer(1,width-22,300)
    pointer(2,width-22,300)
    paint()
    assert.ok(scroll() >= 2200 && scroll() <= 2400, 'minimap targets nearby lines, got '+scroll())
    ui.scrollTo(id,0,0)
    paint()
    bottom()
    assert.equal(scroll(),3600*18)
  }
})

for (const mode of ['false', 'visual']) test('WASM highlights fenced Markdown code without moving the caret in '+(mode==='false'?'source':'visual')+' mode', {skip:!kit}, () => {
  const value = 'γ\n```ts\nconst α = 42; // comment\n```'
  function render(attrs) {
    const {ui, id, copy} = mount(value, 'markdown="'+mode+'" '+attrs)
    ui.styleProperty(id, ...copy('color'), ...copy('#000000'))
    ui.styleProperty(id, ...copy('background'), ...copy('#ffffff'))
    const offset = Buffer.byteLength('γ\n```ts\nconst α')
    assert.ok(ui.setSelectionRange(id, offset, offset))
    const p = ui.frame(460, 220, 1)
    assert.ok(p)
    const pixels = new Uint32Array(ui.memory.buffer, p, 460 * 220).slice()
    return {pixels, caret:Array.from(new Float32Array(ui.memory.buffer, ui.imeRect(), 4))}
  }
  const plain = render('')
  const syntax = render('data-markdown-syntax')
  assert.deepEqual(syntax.caret, plain.caret)
  // Visual mode already colors untagged code. Check that the tagged
  // code row changed and the first line of prose did not.
  const y = Math.floor(plain.caret[1])
  const count = (top, height) => plain.pixels.subarray(top*460,(top+height)*460)
    .filter((pixel,i)=>pixel!==syntax.pixels[top*460+i]).length
  assert.ok(count(y,18)>40)
  assert.equal(count(0,18),0)
})
