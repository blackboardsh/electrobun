// Exercise the real canvas adapter, Spark patch bridge and compiled browser
// engine. The small DOM substitute only supplies input and focus routing.
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {mountUI} from './surface.js'

class Element extends EventTarget {
  constructor(tag) {
    super()
    this.tagName = tag.toUpperCase()
    this.style = {}
    this.children = []
    this.attrs = new Map()
    this.isConnected = true
    this.clientWidth = 320
    this.clientHeight = 180
  }
  append(...children) { this.children.push(...children) }
  querySelectorAll() { return this.children.filter(c => c.tagName === 'CANVAS') }
  setAttribute(name, val) { this.attrs.set(name, String(val)) }
  getAttribute(name) { return this.attrs.get(name) }
  removeAttribute(name) { this.attrs.delete(name) }
  getRootNode() { return document }
  focus() { document.activeElement = this }
  remove() {}
  getBoundingClientRect() { return {left: 4, top: 5} }
  setPointerCapture(id) { this.captured = id }
  hasPointerCapture(id) { return id === this.captured }
}

globalThis.document = {createElement: tag => new Element(tag)}
globalThis.window = new Element('window')
globalThis.ResizeObserver = class { observe() {} disconnect() {} }
globalThis.requestAnimationFrame = () => 1
globalThis.cancelAnimationFrame = () => {}

const file = process.argv[2] ?? (process.env.SPARK_BROWSER_OUT
  ? process.env.SPARK_BROWSER_OUT + '/ui.wasm'
  : new URL('../../../ui-core/zig-out/browser/ui.wasm', import.meta.url))
const module = new WebAssembly.Module(readFileSync(file))
const font = readFileSync(new URL('./JetBrainsMono-Regular.ttf',import.meta.url))

function fixture(host, runtime) {
  const seen = []
  const types = ['pointerdown','pointerup','pointercancel','pointermove','click','contextmenu']
  const view = mountUI(host, runtime, {
    html: '',
    css: 'body{margin:0}div{display:block;width:200px;height:40px}',
    dispatch(id,ui) {
      const e = new Int32Array(ui.memory.buffer, ui.patchEvent(), 12)
      const handle = Math.floor(id / 10), type = types[id % 10]
      seen.push([handle, type, e[7], e[5], e[6]])
      ui.patchResult(handle === 2 && type === 'pointerdown' && e[7] === 1 ? 1 : 0)
    },
  })
  const {ui} = view
  const ops = []
  for (const handle of [1,2,3,4]) {
    ops.push([1,handle,'div'],[3,handle,0,0])
    if (handle === 1) ops.push([6,handle,'data-pointer-capture','buttons'])
    if (handle === 4) ops.push([6,handle,'data-pointer-capture','primary'])
    types.forEach((type,i) => ops.push([8,handle,type,handle*10+i]))
  }
  const packet = []
  const word = n => packet.push(n & 255, n >> 8 & 255, n >> 16 & 255, n >>> 24)
  word(0x31505344); word(0); word(ops.length)
  for (const field of ops.flat()) {
    if (typeof field === 'number') word(field)
    else {
      const data = new TextEncoder().encode(field)
      word(data.length)
      packet.push(...data)
    }
  }
  const p = ui.alloc(packet.length)
  new Uint8Array(ui.memory.buffer,p,packet.length).set(packet)
  new DataView(ui.memory.buffer).setUint32(p+4,packet.length,true)
  if (!ui.applyPatch(p,packet.length) || !ui.frame(320,180,1)) throw Error('Fixture failed')
  return {view,seen}
}

const {view,seen} = fixture(new Element('main'),{module,font})
const {ui,root} = view
const send = (type,button,buttons,y=10,extra={},target=type === 'blur' ? window : root) => {
  const event = Object.assign(new Event(type,{cancelable:true}), {
    isPrimary:true,pointerType:'mouse',pointerId:41,button,buttons,clientX:24,clientY:y+5,...extra,
  })
  target.dispatchEvent(event)
  return event.defaultPrevented
}

// Browsers report intermediate transitions as moves.
assert.ok(send('pointerdown',2,2))
assert.equal(root.captured,41)
assert.ok(send('contextmenu',2,2))
send('pointerdown',0,1,90,{pointerType:'touch',pointerId:42})
send('pointercancel',-1,0,90,{pointerType:'touch',pointerId:42})
assert.ok(ui.hasInternalDrag())
send('pointermove',0,3,90)
send('pointermove',1,7,90)
send('pointermove',0,6,90)
send('pointermove',2,4,90)
assert.ok(ui.hasInternalDrag())
send('pointermove',-1,4,-50)
send('pointerup',1,0,90)
assert.ok(!ui.hasInternalDrag())
send('lostpointercapture',-1,0)
assert.deepEqual(seen.splice(0), [
  [1,'pointerdown',2,20,10], [1,'pointerdown',0,20,90], [1,'pointerdown',1,20,90],
  [1,'pointerup',0,20,90], [1,'pointerup',2,20,90], [1,'pointermove',0,20,-50],
  [1,'pointerup',1,20,90],
])

// WebKit can send an intermediate up. Chromium can drop capture during a
// partial release and target the next event outside before renewal takes effect.
for (const release of ['pointermove','pointerup']) {
  send('pointerdown',0,1)
  send('pointermove',2,3)
  send(release,2,1)
  assert.ok(ui.hasInternalDrag())
  root.captured = undefined
  send('lostpointercapture',-1,1)
  assert.ok(root.hasPointerCapture(41))
  send('pointermove',-1,1,201,{pointerId:42},window)
  send('pointermove',-1,1,201,{},window)
  send('pointerup',0,0,201,{},window)
  assert.ok(!ui.hasInternalDrag())
  send('pointermove',-1,0,201,{},window)
  assert.deepEqual(seen.splice(0),[
    [1,'pointerdown',0,20,10],[1,'pointerdown',2,20,10],[1,'pointerup',2,20,10],
    [1,'pointermove',0,20,201],[1,'pointerup',0,20,201],
  ])
}

// Escape works on a captured surface without an editable field in focus.
send('pointerdown',2,2)
send('pointermove',0,3)
assert.ok(send('keydown',0,0,10,{key:'Escape'}))
send('pointermove',2,1,90)
send('pointerup',0,0,90)
assert.deepEqual(seen.splice(0),[
  [1,'pointerdown',2,20,10],[1,'pointerdown',0,20,10],[1,'pointercancel',0,20,10],
])

for (const type of ['pointercancel','lostpointercapture','blur']) {
  send('pointerdown',1,4)
  send('pointermove',2,6)
  send('lostpointercapture',-1,0,10,{pointerId:42})
  assert.ok(ui.hasInternalDrag())
  send(type,-1,0)
  send('pointerup',2,0,90)
  assert.ok(!ui.hasInternalDrag())
  assert.deepEqual(seen.splice(0),[
    [1,'pointerdown',1,20,10],[1,'pointerdown',2,20,10],[1,'pointercancel',0,20,10],
  ])
}

// Standalone middle presses retain browser defaults unless consumed by the
// event handler. A normal secondary press still uses only contextmenu.
for (const [handle,y,prevent] of [[2,50,true],[3,90,false]]) {
  assert.equal(send('pointerdown',1,4,y),prevent)
  assert.equal(send('mousedown',1,4,y),prevent)
  send('pointerup',1,0,y)
  assert.equal(send('auxclick',1,0,y),prevent)
  assert.deepEqual(seen.splice(0),[[handle,'pointerdown',1,20,y],[handle,'pointerup',1,20,y]])
  send('pointerdown',2,2,y)
  assert.ok(!send('contextmenu',2,2,y))
  send('pointerup',2,0,y)
  assert.deepEqual(seen.splice(0),[[handle,'contextmenu',2,20,y]])
}
for (const pointerType of ['mouse','touch','pen']) {
  send('pointerdown',0,1,90,{pointerType})
  send('pointerup',0,0,90,{pointerType})
  assert.deepEqual(seen.splice(0),[
    [3,'pointerdown',0,20,90],[3,'pointerup',0,20,90],[3,'click',0,20,90],
  ])
}
send('pointerdown',0,1,130)
send('pointermove',-1,1,90)
send('pointerup',0,0,90)
assert.deepEqual(seen.splice(0),[
  [4,'pointerdown',0,20,130],[4,'pointermove',0,20,90],[4,'pointerup',0,20,90],
])
view.dispose()
console.log('GPU UI mouse chords, button capture, cancellation, middle defaults, primary and touch passed')
