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
