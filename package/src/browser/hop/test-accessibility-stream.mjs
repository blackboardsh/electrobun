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
  getAttribute(k) { return this.attributes.get(k) }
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
} finally {
  mirror.dispose()
  if (previous) globalThis.document = previous
  else delete globalThis.document
}
console.log('Semantic mirror protection, unchanged and empty streams passed')
