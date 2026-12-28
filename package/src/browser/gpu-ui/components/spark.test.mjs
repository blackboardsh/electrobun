import {registerHooks} from 'node:module'
import {test} from 'node:test'
import assert from 'node:assert/strict'
import {getEventListeners} from 'node:events'
const hooks=registerHooks({load(url,c,next){
 if(url===new URL('surface.js',import.meta.url).href)return {shortCircuit:true,format:'module',source:'export const mountUI=(h,r,o)=>globalThis.testUI(o),keyboardModifiers=()=>0,loadUI=()=>{}'}
 return next(url,c)
}})
const {mountSpark}=await import('../spark.js')
hooks.deregister()

function fixture(t,reduced=false){
  t.after(()=>{delete globalThis.matchMedia;delete globalThis.ResizeObserver;delete globalThis.testUI})
  const motion=Object.assign(new EventTarget(),{matches:reduced})
  const state={frames:0,invalidations:0,sampled:[]}
  globalThis.matchMedia=query=>{
    assert.equal(query,'(prefers-reduced-motion: reduce)')
    return motion
  }
  globalThis.ResizeObserver=class {observe(){} disconnect(){}}
  globalThis.testUI=opts=>{
    state.input=opts
    const ui={alloc:()=>64,memory:new WebAssembly.Memory({initial:1}),patchDocumentTheme:()=>true,
      focusedNode:()=>1,textInputFlags:()=>0,
      setFrameTime:(_,reduced)=>state.sampled.push(reduced),nextFrameDelay:()=>-1}
    return {root:{},ui,invalidate(){state.invalidations++},dispose(){}}
  }
  const app={workspace:()=>1,frame(){state.frames++},packetLength:()=>12,packetPointer:()=>64,nextEffect:()=>null}
  return {motion,state,mount:opts=>mountSpark({},{instantiate:async()=>app,...opts})}
}

test('transport-only input skips guest frames while normal shortcuts still invalidate',async t=>{
  const {state,mount}=fixture(t)
  const result=await mount({shortcut:(_,e)=>e.key==='a'?'host-only':true,textInput:()=> 'host-only'})
  const {input}=state
  for(let i=0;i<100;i++){
   assert.equal(input.key({key:'a',type:'keydown'}),true)
   assert.equal(input.textInput('a'),true)
   await Promise.resolve()
  }
  assert.equal(state.frames,1)
  assert.equal(state.invalidations,1)
  assert.equal(input.key({key:'Escape',type:'keydown'}),true)
  await Promise.resolve()
  assert.equal(state.frames,2)
  assert.equal(state.invalidations,2)
  result.dispose()
})

test('motion changes wake an idle renderer without guest work and stop after teardown',async t=>{
  const {motion,state,mount}=fixture(t,true)
  const result=await mount()
  const {input}=state
  const paint=()=>{input.beforePaint();input.afterPaint()}
  const change=matches=>{motion.matches=matches;motion.dispatchEvent(new Event('change'))}
  paint()
  assert.equal(state.invalidations,1)
  change(false)
  assert.equal(state.invalidations,2)
  paint()
  change(true)
  assert.equal(state.invalidations,3)
  paint()
  await Promise.resolve()
  assert.deepEqual(state.sampled,[true,false,true])
  assert.equal(state.frames,1)
  result.dispose()
  assert.equal(getEventListeners(motion,'change').length,0)
  await assert.rejects(mount({init(){throw Error('init failed')}}),/init failed/)
  assert.equal(getEventListeners(motion,'change').length,0)
  change(false)
  assert.equal(state.invalidations,3)
})
