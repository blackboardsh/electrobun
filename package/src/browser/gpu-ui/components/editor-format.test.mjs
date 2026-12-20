import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFile } from 'node:fs/promises'
import { join } from 'node:path'
import { surface } from '../surface.js'

const kit=process.env.SPARK_BROWSER_OUT
test('format edits preserve focus, undo history and reject stale snapshots', {skip:!kit}, async()=>{
  const module=await WebAssembly.compile(await readFile(join(kit,'ui.wasm')))
  const {ui,copy}=surface(module,await readFile(join(kit,'Roboto-Subset.ttf')),()=>{})
  assert.ok(ui.mount(...copy('<textarea id="code" data-code-editor></textarea><input id="other">'),...copy('')))
  const code=ui.findView(...copy('#code')),other=ui.findView(...copy('#other'))
  const before='let x="🐇"',after='let x = "🐇"\n'
  const value=()=>{
    const [p,n]=new Uint32Array(ui.memory.buffer,ui.fieldInfo(code),2)
    return new TextDecoder().decode(new Uint8Array(ui.memory.buffer,p,n))
  }
  assert.ok(ui.loadField(code,...copy(before)))
  ui.focusNode(other)
  assert.equal(ui.applyEditorFormat(code,...copy('old'),...copy(after),100),0)
  assert.equal(ui.applyEditorFormat(code,...copy(before),...copy(after),2),0)
  assert.equal(value(),before)
  assert.ok(ui.applyEditorFormat(code,...copy(before),...copy(after),100))
  assert.equal(ui.focusedNode(),other)
  assert.equal(value(),after)
  ui.focusNode(code)
  ui.editKey(...copy('z'),false,true,false)
  assert.equal(value(),before)
  ui.editKey(...copy('z'),true,true,false)
  assert.equal(value(),after)
})

test('completion with import and UTF-8 caret preserves the original selection across undo', {skip:!kit}, async()=>{
  const module=await WebAssembly.compile(await readFile(join(kit,'ui.wasm')))
  const {ui,copy}=surface(module,await readFile(join(kit,'Roboto-Subset.ttf')),()=>{})
  assert.ok(ui.mount(...copy('<textarea id="code" data-code-editor></textarea>'),...copy('')))
  const code=ui.findView(...copy('#code'))
  const before='🐇.ho', after='import "foo"\n🐇.hop()'
  const cursor=Buffer.byteLength(after)-1
  const state=()=>{
    const [p,n,a,c]=new Uint32Array(ui.memory.buffer,ui.fieldInfo(code),4)
    return [new TextDecoder().decode(new Uint8Array(ui.memory.buffer,p,n)),a,c]
  }
  assert.ok(ui.loadField(code,...copy(before)))
  ui.focusNode(code)
  ui.editKey(...copy('a'),false,true,false)
  const selected=state()
  assert.deepEqual(selected,[before,0,Buffer.byteLength(before)])
  const apply=(offset,limit=100,expected=before)=>ui.applyEditorCompletion(code,...copy(expected),...copy(after),offset,limit)
  assert.equal(apply(cursor,100,'old'),0)
  assert.equal(apply(cursor,2),0)
  assert.equal(apply(14),0) // Inside a four-byte code point.
  assert.equal(apply(cursor+2),0)
  assert.deepEqual(state(),selected)
  assert.ok(apply(cursor))
  assert.equal(ui.focusedNode(),code)
  assert.deepEqual(state(),[after,cursor,cursor])
  ui.focusNode(code)
  ui.editKey(...copy('z'),false,true,false)
  assert.deepEqual(state(),selected)
  ui.editKey(...copy('z'),true,true,false)
  assert.deepEqual(state(),[after,cursor,cursor])
  assert.ok(apply(0,100,after))
  assert.deepEqual(state(),[after,0,0])
  ui.editKey(...copy('z'),false,true,false)
  assert.deepEqual(state(),selected)
})

test('WASM diagnostics paint underlines on unfocused code and clear on change', {skip:!kit}, async()=>{
  const module=await WebAssembly.compile(await readFile(join(kit,'ui.wasm')))
  const {ui,copy}=surface(module,await readFile(join(kit,'Roboto-Subset.ttf')),()=>{})
  assert.ok(ui.mount(...copy('<textarea id="code" data-code-editor></textarea>'),...copy('#code{display:block;width:210px;height:60px;background:white;color:black}')))
  const code=ui.findView(...copy('#code'))
  const before='first token'
  assert.ok(ui.loadField(code,...copy(before)))
  const publish=(text,ranges)=>ui.setEditorDiagnostics(code,...copy(text),...copy(new Uint8Array(Uint32Array.from(ranges).buffer)))
  const reds=()=>{
    const ptr=ui.frame(240,80,1)
    assert.ok(ptr)
    const pixels=new Uint8Array(ui.memory.buffer,ptr,240*80*4)
    let n=0
    for(let i=0;i<pixels.length;i+=4)if(pixels[i]>pixels[i+1]+80)n++
    return n
  }
  assert.equal(reds(),0)
  assert.ok(publish(before,[0,5,1]))
  assert.equal(publish('stale',[]),0)
  assert.ok(reds()>4)
  assert.ok(publish(before,[]))
  assert.equal(reds(),0)
  assert.ok(publish(before,[0,5,1]))
  assert.ok(reds()>4)
  assert.ok(ui.applyEditorCompletion(code,...copy(before),...copy('next token'),4,100))
  assert.equal(reds(),0)
})

test('multi-selection clipboard, password isolation and paste history', {skip:!kit}, async()=>{
  const module=await WebAssembly.compile(await readFile(join(kit,'ui.wasm')))
  const {ui,copy}=surface(module,await readFile(join(kit,'Roboto-Subset.ttf')),()=>{})
  assert.ok(ui.mount(...copy('<textarea id="code" data-code-editor></textarea><input type="password" id="password">'),...copy('')))
  const code=ui.findView(...copy('#code')),password=ui.findView(...copy('#password'))
  const key=(name,primary=false)=>ui.editKey(...copy(name),false,primary,false)
  const text=ptr=>{
    const [p,n]=new Uint32Array(ui.memory.buffer,ptr,2)
    return new TextDecoder().decode(new Uint8Array(ui.memory.buffer,p,n))
  }
  const initial='abc + abc'
  assert.ok(ui.loadField(code,...copy(initial)))
  ui.focusNode(code)
  key('Home')
  key('d',true)
  key('d',true)
  assert.equal(ui.editorSelectionCount(code),2)
  assert.equal(text(ui.selectionBytes()),'abc\nabc')
  ui.clearSelectionBytes()
  assert.ok(ui.pasteText(...copy('🐇\n雪')))
  assert.equal(text(ui.fieldInfo(code)),'🐇 + 雪')
  key('z',true)
  assert.equal(text(ui.fieldInfo(code)),initial)
  assert.equal(ui.editorSelectionCount(code),2)
  assert.ok(ui.loadField(password,...copy('private')))
  ui.focusNode(password)
  key('a',true)
  assert.equal(ui.selectionBytes(),0)
  assert.equal(ui.editorSelectionCount(code),1)
})
