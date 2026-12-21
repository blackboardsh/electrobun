import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {imeFixture} from './ime-fixture.mjs'

// Browser-free event fixture. The real Spark adapter, engine, input bindings,
// field selection and undo stack all run against the compiled browser Wasm.
class Element {
  constructor(tag) {
    this.tagName = tag.toUpperCase()
    this.style = {}
    this.attrs = new Map()
    this.listeners = new Map()
    this.children = []
    this.clientWidth = 500
    this.clientHeight = 420
    this.value = ''
  }
  getRootNode() { return document }
  append(...items) { for (const item of items) { item.parent=this; this.children.push(item) } }
  remove() {
    if (this.parent) this.parent.children.splice(this.parent.children.indexOf(this),1)
    this.parent = null
  }
  setAttribute(k,v) { this.attrs.set(k,String(v)) }
  getAttribute(k) { return this.attrs.get(k) }
  removeAttribute(k) { this.attrs.delete(k) }
  querySelectorAll() { return this.children.filter(n=>n.tagName==='CANVAS') }
  getBoundingClientRect() { return {left:0,top:0} }
  setPointerCapture() {}
  addEventListener(type,callback,options={}) {
    if (!this.listeners.has(type)) this.listeners.set(type,[])
    this.listeners.get(type).push({callback,signal:options.signal})
  }
  emit(type,props={}) {
    const e={target:this,type,timeStamp:123,shiftKey:false,ctrlKey:false,altKey:false,metaKey:false,
      preventDefault(){this.defaultPrevented=true},stopPropagation(){this.stopped=true},...props}
    for(let node=this; node && !e.stopped; node=node.parent) {
      for(const {callback,signal} of node.listeners.get(type)||[]) if(!signal?.aborted)callback(e)
    }
    return !!e.defaultPrevented
  }
  focus() {
    const old=document.activeElement
    if (old===this) return
    document.activeElement=this
    old?.emit('focusout',{relatedTarget:this})
    this.emit('focus',{relatedTarget:old})
  }
}
globalThis.document = {createElement:tag=>new Element(tag)}
globalThis.window = new Element('window')
globalThis.matchMedia = ()=>({matches:false})
globalThis.ResizeObserver = class { observe(){} disconnect(){} }
globalThis.requestAnimationFrame = ()=>1
globalThis.cancelAnimationFrame = ()=>{}

const kit = process.env.SPARK_BROWSER_OUT
const file = process.argv[2] ?? (kit ? kit+'/ui.wasm' : new URL('../../../ui-core/zig-out/browser/ui.wasm',import.meta.url))
const module = new WebAssembly.Module(readFileSync(file))
const font = readFileSync(new URL('./JetBrainsMono-Regular.ttf',import.meta.url))
const {spark,keys,inputs,terminal}=await imeFixture(new Element('main'),{module,font},[
  ['first','input',{value:'alpha'}], ['next','input',{}],
  ['private','input',{'data-private':'token'}], ['secret','input',{type:'password'}],
  ['term','textarea',{readonly:'','data-gpu-terminal':'true'}],
  ['readonly','textarea',{readonly:''}], ['disabled','input',{disabled:''}],
  ['button','button',{}], ['editor','textarea',{'data-code-editor':'',value:'abc'}],
  ['notes','textarea',{markdown:'visual'}], ['token','textarea',{'data-private':''}],
], 'input,textarea,button{display:block;width:260px;height:32px;font:14px/20px monospace;padding:0;border:0;margin:0}')
const {surface}=spark, {ui,root}=surface
assert.ok(ui.frame(500,420,1))
const field=id=>surface.field('#'+id)
const focus=id=>{
  surface.focus('#'+id)
  assert.equal(ui.focusedNode(),surface.node('#'+id))
  return document.activeElement
}
const compose=(el,data)=>{
  el.emit('compositionstart')
  el.emit('compositionupdate',{data})
  el.value=data
  el.emit('input',{inputType:'insertCompositionText',isComposing:true,data})
  el.emit('compositionend',{data})
}

const box=focus('first')
assert.equal(box.tagName,'INPUT')
assert.equal(box.value,'')
assert.equal(parseFloat(box.style.left),new Float32Array(ui.memory.buffer,ui.imeRect(),4)[0])
assert.ok(ui.setSelectionRange(ui.focusedNode(),1,4))
box.emit('compositionstart')
box.emit('compositionupdate',{data:'nihon'})
assert.equal(box.style.opacity,'1')
box.emit('input',{isComposing:true,data:'にほん',inputType:'insertCompositionText'})
assert.equal(box.emit('keydown',{key:'Enter',keyCode:229}),false)
assert.deepEqual(keys,[])
assert.deepEqual(inputs,[])
assert.equal(field('first'),'alpha')
box.emit('compositionend',{data:'日本語🐇'})
assert.equal(box.style.opacity,'0')
box.emit('keyup',{key:'Enter',isComposing:false})
assert.deepEqual(keys,[])
box.emit('input',{inputType:'insertText',data:'日本語🐇'})
assert.equal(field('first'),'a日本語🐇a')
assert.equal(box.value,'')
assert.equal(inputs.filter(e=>e.value==='a日本語🐇a').length,1)
assert.ok(box.emit('keydown',{key:'z',ctrlKey:true}))
assert.equal(field('first'),'alpha')
assert.ok(box.emit('keydown',{key:'x'}))
assert.equal(field('first'),'axa')
box.emit('compositionstart')
box.value='cancel'
box.emit('compositionend',{data:''})
assert.equal(field('first'),'axa')
assert.equal(box.value,'')
assert.equal(box.emit('keydown',{key:'Dead'}),false)
assert.equal(box.emit('keydown',{key:'@',ctrlKey:true,altKey:true,getModifierState:k=>k==='AltGraph'}),false)
box.emit('input',{data:'@',inputType:'insertText'})
assert.equal(field('first'),'ax@a')
assert.ok(!keys.includes('@'))

const clipboard={data:'',setData(kind,data){this.data=data},getData(){return this.data}}
assert.ok(ui.setSelectionRange(ui.focusedNode(),1,3))
assert.ok(box.emit('copy',{clipboardData:clipboard}))
assert.equal(clipboard.data,'x@')
assert.ok(box.emit('cut',{clipboardData:clipboard}))
assert.equal(field('first'),'aa')
assert.ok(box.emit('paste',{clipboardData:clipboard}))
assert.equal(field('first'),'ax@a')
box.emit('input',{inputType:'insertFromPaste',data:'x@'})
assert.equal(field('first'),'ax@a')

box.emit('compositionstart')
ui.focusNode(surface.node('#next'))
box.emit('compositionend',{data:'stale'})
box.emit('paste',{clipboardData:clipboard})
const next=focus('next')
compose(box,'stale')
assert.equal(field('next'),'')
assert.equal(field('first'),'ax@a')
compose(next,'👌')
assert.equal(field('next'),'👌')
assert.deepEqual(terminal,[])
assert.ok(next.emit('keydown',{key:'Tab',shiftKey:true}))
assert.equal(ui.focusedNode(),surface.node('#first'))
assert.notEqual(document.activeElement,next)
document.activeElement.emit('input',{data:'👍',inputType:'insertText'})
assert.equal(field('first'),'👍')
assert.equal(field('next'),'👌')

// Multiple browser input fragments must form one committed, undoable edit.
const editor=focus('editor')
assert.equal(editor.tagName,'TEXTAREA')
// Match the keyboard layout to the event. Node's navigator.platform is
// the CI host, even for a synthetic Option+Shift+F on a US Mac keyboard.
function withKeyboard(platform,run) {
  const original=Object.getOwnPropertyDescriptor(navigator,'platform')
  Object.defineProperty(navigator,'platform',{value:platform,configurable:true})
  try { run() }
  finally {
    if(original)Object.defineProperty(navigator,'platform',original)
    else delete navigator.platform
  }
}
const keyboards=[['MacIntel','Ï'],['Linux x86_64','F'],['Win32','F']]
for(const [platform,key] of keyboards)withKeyboard(platform,()=>{
  const formatKey={key,code:'KeyF',altKey:true,shiftKey:true}
  const before=inputs.length
  assert.ok(editor.emit('keydown',formatKey))
  assert.ok(inputs.length>before)
  assert.equal(inputs.at(-1).key,'f')
  assert.equal(field('editor'),'abc')
  assert.equal(editor.emit('keydown',{...formatKey,getModifierState:k=>k==='AltGraph'}),false)
  assert.equal(editor.emit('keydown',{...formatKey,isComposing:true}),false)
  editor.emit('keyup',formatKey)
})
assert.equal(field('editor'),'abc')
assert.ok(ui.setSelectionRange(ui.focusedNode(),3,0))
const multiline=(el,inputType,data)=>el.emit('beforeinput',{cancelable:true,inputType,data})
assert.ok(multiline(editor,'insertText','one\ntwo\r\nthree\rfour'))
assert.equal(field('editor'),'one\ntwo\nthree\nfour')
assert.ok(editor.emit('keydown',{key:'z',metaKey:true}))
assert.equal(field('editor'),'abc')
assert.ok(multiline(editor,'insertParagraph',null))
assert.equal(field('editor'),'\n')
assert.ok(multiline(editor,'insertFromDictation','one\ntwo'))
assert.ok(multiline(editor,'insertReplacementText','!'))
assert.equal(field('editor'),'\none\ntwo!')
editor.emit('compositionstart')
assert.equal(multiline(editor,'insertText','marked'),false)
editor.emit('compositionend',{data:'雪'})
editor.emit('input',{inputType:'insertText',data:'雪'})
assert.ok(multiline(editor,'insertText','🐇'))
assert.equal(field('editor'),'\none\ntwo!雪🐇')
for(const expected of ['\none\ntwo!雪','\none\ntwo!','\none\ntwo']){
  editor.emit('keydown',{key:'z',ctrlKey:true})
  assert.equal(field('editor'),expected)
}
for(const expected of ['\none\ntwo!','\none\ntwo!雪','\none\ntwo!雪🐇']){
  editor.emit('keydown',{key:'z',ctrlKey:true,shiftKey:true})
  assert.equal(field('editor'),expected)
}
const notes=focus('notes')
assert.equal(notes.tagName,'TEXTAREA')
for(const [platform] of keyboards)withKeyboard(platform,()=>{
  // In an ordinary textarea, Option and AltGr belong to the input method.
  const option=platform==='MacIntel'
  const before=inputs.length
  assert.equal(notes.emit('keydown',{key:'Ï',code:'KeyF',altKey:true,shiftKey:true,
    ctrlKey:!option,getModifierState:k=>!option && k==='AltGraph'}),false)
  assert.equal(inputs.length,before)
  assert.equal(field('notes'),'')
})
multiline(editor,'insertText','stale')
assert.ok(multiline(notes,'insertText','one\ntwo'))
assert.equal(field('notes'),'one\ntwo')
assert.equal(field('editor'),'\none\ntwo!雪🐇')
const speech=focus('next')
assert.ok(multiline(speech,'insertDictation','Hello'))
assert.equal(field('next'),'Hello')
assert.equal(multiline(speech,'insertParagraph',null),false)

let leaked=false
for (const name of ['input','compositionstart','compositionupdate','compositionend'])
  root.addEventListener(name,()=>{leaked=true})
for (const id of ['private','secret','token']) {
  keys.length=inputs.length=0
  const el=focus(id)
  assert.equal(el.type,'password')
  compose(el,'秘密')
  assert.equal(leaked,false)
  el.value='秘密'
  el.emit('input',{isComposing:true,inputType:'insertCompositionText',data:'秘密'})
  assert.ok(el.emit('keydown',{key:'π'}))
  el.emit('keyup',{key:'π'})
  assert.equal(field(id),'秘密π')
  assert.equal(el.value,'')
  assert.ok(ui.setSelectionRange(ui.focusedNode(),0,8))
  clipboard.data=''
  assert.ok(el.emit('cut',{clipboardData:clipboard}))
  assert.equal(clipboard.data,'')
  assert.equal(field(id),'秘密π')
  assert.ok(inputs.length>0 && inputs.every(e=>!e.value && !e.key))
  assert.deepEqual(keys,[])
  assert.deepEqual(terminal,[])
}
for (const id of ['button','disabled','readonly']) assert.equal(focus(id),root)
surface.setImeCaret(surface.node('#term'),[125,109,1,18])
const term=focus('term')
assert.equal(term.style.left,'125px')
assert.equal(term.style.top,'109px')
compose(term,'漢字')
term.emit('input',{inputType:'insertFromComposition',data:'漢字'})
assert.deepEqual(terminal,['漢字'])
assert.equal(field('term'),'')
const other=new Element('input')
root.append(other)
term.emit('compositionstart')
other.focus()
assert.equal(ui.focusedNode(),0)
term.emit('compositionend',{data:'late'})
other.emit('keydown',{key:'unrelated'})
other.emit('keyup',{key:'unrelated'})
compose(other,'unrelated')
assert.deepEqual(terminal,['漢字'])
assert.ok(!keys.includes('unrelated'))

// A cancelled drag cannot turn into a click, including after another
// pointer loses capture. A normal release followed by lost capture is safe.
ui.frame(500,420,1)
const [left,top]=surface.bounds('#button')
const pointer={pointerId:4,isPrimary:true,button:0,clientX:left+5,clientY:top+8}
inputs.length=0
for (const cancel of ['lostpointercapture','blur']) {
  root.emit('pointerdown',pointer)
  if (cancel==='blur') window.emit('blur')
  else root.emit(cancel,pointer)
  root.emit('pointerup',pointer)
  assert.equal(inputs.length,0)
}
root.emit('pointerdown',pointer)
root.emit('lostpointercapture',{pointerId:42})
root.emit('pointerup',pointer)
root.emit('lostpointercapture',pointer)
assert.equal(inputs.length,1)
const drag=ui.hasInternalDrag
ui.hasInternalDrag=()=>true
root.emit('keydown',{key:'Escape'})
assert.ok(!keys.includes('Escape'))
ui.hasInternalDrag=drag
const last=focus('term')
last.emit('compositionstart')
spark.dispose()
last.emit('compositionend',{data:'disposed'})
assert.deepEqual(terminal,['漢字'])
console.log('Spark IME focus, input, undo, clipboard, private fields, terminal routing and press cancellation passed')
