// Browser adapter unit test for redaction and retained state, without a DOM.
import assert from 'node:assert/strict'
import {accessibility} from './accessibility.js'

class Element {
  style = {}
  dataset = {set kind(v){this.key=String(v)},get kind(){return this.key}}
  attributes = new Map()
  querySelectorAll() { return [] }
  append(el) { this.firstChild = el; el.parent = this }
  insertBefore(el) { this.append(el) }
  hasAttribute(k) { return this.attributes.has(k) }
  styleReads = 0
  getAttribute(k) {
    if (k === 'style') this.styleReads++
    return this.attributes.get(k)
  }
  setAttribute(k,v) { this.attributes.set(k,String(v)) }
  removeAttribute(k) { this.attributes.delete(k) }
  remove() { this.parent.firstChild = null }
}
const root = new Element()
const memory = new WebAssembly.Memory({initial:1})
const packet = new DataView(memory.buffer)
let ptr = 0
const ui = {memory,semantics:()=>ptr,isPassword:()=>false}
function publish(bits,value='') {
  ptr = 8
  const bytes = new TextEncoder().encode(value)
  packet.setUint32(8,1,true)
  packet.setUint32(12,1,true)
  packet.setUint32(16,0xffffffff,true)
  packet.setUint8(20,5)
  packet.setUint16(22,bits,true)
  packet.setUint32(56,bytes.length,true)
  new Uint8Array(memory.buffer,60,bytes.length).set(bytes)
  packet.setUint32(60+bytes.length,0,true)
  mirror.update()
}
const previous = globalThis.document
globalThis.document = {createElement:()=>new Element()}
const mirror = accessibility(root,ui)
try {
  publish(0,'public')
  const field = root.firstChild.firstChild
  assert.equal(field.value,'public')
  publish(1<<11)
  assert.equal(field.type,'password')
  assert.equal(field.value,'')
  ptr = 0
  mirror.update()
  assert.equal(root.firstChild.firstChild,field)
  publish(0,'restored')
  assert.equal(field.type,'text')
  assert.equal(field.value,'restored')
  packet.setUint32(8,0,true)
  mirror.update()
  assert.equal(root.firstChild.firstChild,null)

  // Each row has a 40-byte header and three empty length-prefixed strings.
  // Scrolling the whole group must not touch the child's CSS. Moving only
  // the parent while the child stays put must change the relative offset.
  function scroll(y, childY, bits, level) {
    new Uint8Array(memory.buffer,8,108).fill(0)
    packet.setUint32(8,2,true)
    packet.setUint32(12,1,true)
    packet.setUint32(16,0xffffffff,true)
    packet.setFloat32(28,y,true)
    packet.setUint32(64,2,true)
    packet.setUint8(72,3) // checkbox, parent index zero
    packet.setUint8(73,level)
    packet.setUint16(74,bits,true)
    packet.setFloat32(80,childY,true)
    mirror.update()
  }
  scroll(10,20,0,1)
  const group = root.firstChild.firstChild, row = group.firstChild
  assert.match(row.attributes.get('style'),/top:10px;/)
  assert.equal(row.getAttribute('aria-checked'),'false')
  assert.equal(row.getAttribute('aria-level'),'1')
  const reads = row.styleReads
  scroll(5,15,4,2)
  assert.equal(group.firstChild,row)
  assert.equal(row.styleReads,reads)
  assert.equal(row.getAttribute('aria-checked'),'true')
  assert.equal(row.getAttribute('aria-level'),'2')
  scroll(2,15,8,0)
  assert.match(row.attributes.get('style'),/top:13px;/)
  assert.equal(row.getAttribute('aria-checked'),'mixed')
  assert.equal(row.hasAttribute('aria-level'),false)
} finally {
  mirror.dispose()
  if (previous) globalThis.document = previous
  else delete globalThis.document
}
console.log('Semantic mirror protection, unchanged and empty streams passed')
