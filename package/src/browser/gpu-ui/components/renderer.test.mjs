import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {loadUI,createWindowRenderer} from './surface.js'
import {reportRenderer} from '../webgpu.js'
import {createSurface} from '../../hop/runtime.js'

// Use the real loader and engine with isolated asset responses and GPU stubs.
const file=process.env.SPARK_BROWSER_OUT
  ? process.env.SPARK_BROWSER_OUT+'/ui.wasm'
  : new URL('../../../ui-core/zig-out/browser/ui.wasm',import.meta.url)
const wasm=readFileSync(file)
const font=readFileSync(new URL('./JetBrainsMono-Regular.ttf',import.meta.url))
const base='https://fixture.invalid/'
let shaders=0
globalThis.fetch=async url=>{
  if(url.pathname==='/ui.wgsl'){shaders++;return new Response('shader')}
  return new Response(url.pathname==='/ui.wasm'?wasm:font)
}
const gpu={requestAdapter:async()=>null}
Object.defineProperty(globalThis,'navigator',{value:{},configurable:true})
assert.equal((await loadUI(base)).fallbackReason,'webgpu-unavailable')
navigator.gpu=gpu
assert.equal((await loadUI(base,{cpu:true})).fallbackReason,'forced')
assert.equal(shaders,0)
assert.equal((await loadUI(base)).fallbackReason,'adapter-unavailable')
gpu.requestAdapter=async()=>{throw Error('driver details')}
assert.equal((await loadUI(base)).fallbackReason,'adapter-unavailable')
gpu.requestAdapter=async()=>({requestDevice:async()=>{throw Error('private device name')}})
assert.equal((await loadUI(base)).fallbackReason,'init-failed')
gpu.getPreferredCanvasFormat=()=>'rgba8unorm'
gpu.requestAdapter=async()=>({requestDevice:async()=>({
  createShaderModule:()=>({}),createRenderPipelineAsync:async()=>({})
})})
const kit=await loadUI(base)
assert.ok(kit.graphics)
assert.equal(kit.fallbackReason,undefined)

// The GPU device can initialize while acquiring a canvas context still fails.
const host={style:{},append(){},prepend(){}}
globalThis.document={createElement:()=>({
  style:{},setAttribute(){},remove(){},
  getContext:type=>type==='webgpu'?null:{putImageData(){}}
})}
globalThis.ImageData=class {}
globalThis.cancelAnimationFrame=()=>{}
const view=createSurface(kit,host)
assert.ok(view.ui.mount(...view.copy('<div>Hello</div>'),...view.copy('')))
assert.equal(view.paint(80,40,1),'CPU')
assert.equal(view.fallbackReason,'init-failed')
view.dispose()
const shared=createWindowRenderer(host,kit)
const region=shared.attach(host,()=>{},{})
assert.equal(region.renderer,'CPU')
assert.equal(region.fallbackReason,'init-failed')
region.dispose()
shared.dispose()

const attrs=new Map()
let writes=0
const root={
  getAttribute:k=>attrs.get(k),
  setAttribute(k,v){writes++;attrs.set(k,v)},
  removeAttribute(k){writes++;attrs.delete(k)}
}
reportRenderer(root,'CPU','frame-unsupported')
reportRenderer(root,'CPU','frame-unsupported')
assert.equal(writes,2,'unchanged frames should not mutate the DOM')
reportRenderer(root,'CPU','private device name')
assert.equal(attrs.get('data-renderer-fallback'),'unknown')
reportRenderer(root,'WebGPU')
assert.deepEqual([...attrs],[['data-renderer','WebGPU']])
console.log('GPU UI renderer diagnostics passed')
