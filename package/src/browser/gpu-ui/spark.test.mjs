import {registerHooks} from 'node:module'
import {test} from 'node:test'
import assert from 'node:assert/strict'
const root=new URL('.',import.meta.url)
const hooks=registerHooks({load(url,c,next){
 if(url===new URL('components/surface.js',root).href)return {shortCircuit:true,format:'module',source:'export const mountUI=(h,r,o)=>globalThis.testUI(o),keyboardModifiers=()=>0,loadUI=()=>{}'}
 return next(url,c)
}})
const {mountSpark}=await import(new URL('spark.js',root))
hooks.deregister()
test('transport-only input skips guest frames while normal shortcuts still invalidate',async t=>{
  t.after(()=>{delete globalThis.matchMedia;delete globalThis.ResizeObserver;delete globalThis.testUI})
  let input,frames=0,paints=0
  globalThis.matchMedia=()=>({matches:false})
  globalThis.ResizeObserver=class {observe(){} disconnect(){}}
  globalThis.testUI=opts=>{
   input=opts
   return {root:{},ui:{focusedNode:()=>1,textInputFlags:()=>0,patchDocumentTheme:()=>true,alloc:()=>64,memory:new WebAssembly.Memory({initial:1})},invalidate(){paints++},dispose(){}}
  }
  const app={workspace:()=>1,frame(){frames++},packetLength:()=>12,packetPointer:()=>64,nextEffect:()=>null}
  const result=await mountSpark({},{instantiate:async()=>app,shortcut:(_,e)=>e.key==='a'?'host-only':true,textInput:()=> 'host-only'})
  for(let i=0;i<100;i++){
   assert.equal(input.key({key:'a',type:'keydown'}),true)
   assert.equal(input.textInput('a'),true)
   await Promise.resolve()
  }
  assert.equal(frames,1)
  assert.equal(paints,1)
  assert.equal(input.key({key:'Escape',type:'keydown'}),true)
  await Promise.resolve()
  assert.equal(frames,2)
  assert.equal(paints,2)
  result.dispose()
})
