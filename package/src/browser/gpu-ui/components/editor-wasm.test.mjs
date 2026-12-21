import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {join} from 'node:path'
import {surface} from '../surface.js'

const kit = process.env.SPARK_BROWSER_OUT
const path = process.argv[2] ?? (kit ? join(kit, 'ui.wasm') : new URL('../../../ui-core/zig-out/browser/ui.wasm', import.meta.url))
const wasm = new WebAssembly.Module(readFileSync(path))
const font = readFileSync(new URL('./JetBrainsMono-Regular.ttf', import.meta.url))
// Exercise the same DSP1 value echo and key dispatch as a Spark editor.
function patch(...records) {
  const bytes=[]
  function word(n){ bytes.push(n&255,n>>8&255,n>>16&255,n>>>24) }
  word(0x31505344)
  word(0)
  word(records.length)
  for(const record of records) for(const field of record){
    if(typeof field==='number') word(field)
    else {
      const value=new TextEncoder().encode(field)
      word(value.length)
      bytes.push(...value)
    }
  }
  const result=new Uint8Array(bytes)
  new DataView(result.buffer).setUint32(4,result.length,true)
  return result
}
for (const primary of [8,2]) {
  let typed='',keys=0,guestMods
  const {ui,copy}=surface(wasm,font,id=>{
    const [ptr,len,,,mods]=new Uint32Array(ui.memory.buffer,ui.patchEvent(),5)
    if(id===7){assert.equal(len,0);keys++;guestMods=mods}
    if(id===8) typed=new TextDecoder().decode(new Uint8Array(ui.memory.buffer,ptr,len))
    ui.patchResult(0)
  },()=>{})
  const source='alpha beta\nalpha gamma\nalphabets'
  assert.ok(ui.mount(...copy(''),
    ...copy('textarea{width:350px;height:110px;white-space:pre;font-size:14px;line-height:20px;padding-left:58px;color:black;background:white;border:0}')))
  assert.ok(ui.applyPatch(...copy(patch([1,1,'textarea'],[3,1,0,0],[6,1,'data-code-editor',''],
    [6,1,'data-key-only',''],[6,1,'data-line-numbers',''],[6,1,'value',source],
    [8,1,'keydown',7],[8,1,'input',8]))))
  const id=ui.findView(...copy('textarea'))
  function paint(){
    const p=ui.frame(400,140,1)
    assert.ok(p)
    return new Uint32Array(ui.memory.buffer,p,400*140).slice()
  }
  function text(){
    const [start,len]=new Uint32Array(ui.memory.buffer,ui.fieldInfo(id),5)
    return new TextDecoder().decode(new Uint8Array(ui.memory.buffer,start,len))
  }
  function key(k,m=primary){
    ui.patchKey(...copy(k),m,1)
    ui.patchKey(...copy(k),m,0)
  }
  const pixels=paint()
  // Each visible source line has ink inside the reserved left padding.
  for(let line=0;line<3;line++) {
    const shades=new Set()
    for(let y=10+20*line;y<28+20*line;y++) for(let x=35;x<60;x++) shades.add(pixels[y*400+x])
    assert.ok(shades.size>1,'missing gutter line '+(line+1))
  }
  assert.equal(ui.nextFrameDelay(),-1)
  ui.focusNode(id)
  // Long idle before focus: show the caret right away, then wake only
  // at a transition. An intervening frame preserves the blink phase.
  ui.setFrameTime(8.625,false)
  const visible=paint()
  assert.equal(ui.nextFrameDelay(),500)
  ui.setFrameTime(9,false)
  assert.deepEqual(paint(),visible)
  assert.equal(ui.nextFrameDelay(),125)
  ui.setFrameTime(9.125,false)
  assert.notDeepEqual(paint(),visible)
  assert.equal(ui.nextFrameDelay(),500)
  ui.setFrameTime(9.625,false)
  assert.deepEqual(paint(),visible)
  // Mac/Linux shortcut layout is a host hint. A guest receives only
  // the four DOM modifier bits, even when the editor consumes the key.
  key('Home',primary | (primary===8 ? 32 : 16))
  assert.equal(guestMods,primary)
  key('ArrowRight',32|4)
  assert.equal(guestMods,4)
  assert.equal(new Uint32Array(ui.memory.buffer,ui.fieldInfo(id),4)[3],5)
  key('Home')
  key('d')
  key('d')
  assert.equal(ui.editorSelectionCount(id),2)
  const [ptr,len]=new Uint32Array(ui.memory.buffer,ui.selectionBytes(),2)
  assert.equal(new TextDecoder().decode(new Uint8Array(ui.memory.buffer,ptr,len)),'alpha\nalpha')
  ui.clearSelectionBytes()
  key('x')
  assert.equal(text(),source,'browser cut must wait for clipboard event')
  ui.editKey(...copy('π'),false,false,true,false,false)
  assert.equal(text(),'π beta\nπ gamma\nalphabets')
  assert.equal(typed,text())
  assert.ok(keys>=4)
  assert.ok(ui.applyPatch(...copy(patch([6,1,'value',typed]))))
  assert.equal(ui.editorSelectionCount(id),2)
  paint()
  key('z')
  assert.equal(text(),source)
  assert.equal(ui.editorSelectionCount(id),2)
  key('Escape',0)
  assert.equal(ui.editorSelectionCount(id),1)
}
console.log('Spark editor gutter, Cmd/Ctrl+D, clipboard, UTF-8 multi-edit and undo passed')
