import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {test} from 'node:test'
import {surface} from './surface.js'
import {registerFace} from './fonts.js'

test('normal, weighted and italic faces share a family without replacing one another', () => {
  const calls=[]
  const api={
    addFont(name,face){ calls.push([name,face,400,false]);return true },
    addFontFace(name,face,weight,italic){ calls.push([name,face,weight,italic]);return true }
  }
  const registry=new Map(), regular=Uint8Array.of(1), bold=Uint8Array.of(2)
  const add=(input,name='My Font')=>registerFace(api,v=>[v],name,input,registry)
  add(regular)
  add({data:bold,weight:620})
  add({data:bold,weight:620},'MY FONT')
  add({data:bold,weight:620,italic:true})
  assert.deepEqual(calls.map(x=>x.slice(2)),[[400,false],[620,false],[620,true]])
  assert.throws(()=>add({data:regular,weight:620}),/same font resource/)
  for (const weight of [NaN,0,-1,Infinity,1001,'bold']) assert.throws(()=>add({data:regular,weight}),TypeError)
  assert.throws(()=>add({data:regular,italic:1}),TypeError)
  assert.throws(()=>add(new Uint8Array()),TypeError)
  assert.throws(()=>add(new Float64Array(4)),TypeError)
  assert.throws(()=>add(regular,''),TypeError)
  assert.equal(calls.length,3)
})

test('registers style descriptors on the compiled browser engine', () => {
  const module=new WebAssembly.Module(readFileSync(new URL('../../ui-core/zig-out/browser/ui.wasm',import.meta.url)))
  const font=readFileSync(new URL('./components/JetBrainsMono-Regular.ttf',import.meta.url))
  const {ui,copy}=surface(module,font,()=>{},()=>{})
  registerFace(ui,copy,'Labels',font)
  registerFace(ui,copy,'Labels',{data:font,weight:650})
  registerFace(ui,copy,'Labels',{data:font,weight:650,italic:true})
  assert.equal(ui.addFontFace(...copy('Labels'),...copy(font),NaN,0),0)
  assert.ok(ui.mount(...copy('<div>Workspace</div>'),...copy('div{font-family:Labels;font-weight:650}')))
})
