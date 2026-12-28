import {test} from 'node:test'
import assert from 'node:assert/strict'
import {getEventListeners} from 'node:events'
import {registerHooks} from 'node:module'

// Exercise the app-window paint loop with an engine that goes idle after
// each paint. No input, timers or animation frames can wake it implicitly.
const hooks=registerHooks({load(url,c,next){
  if(url===new URL('../surface.js',import.meta.url).href)
    return {shortCircuit:true,format:'module',source:'export const surface=ui=>({ui})'}
  return next(url,c)
}})
const {createSurface}=await import('../../hop/runtime.js')
hooks.deregister()

test('app surfaces wake for motion changes only while attached and active',t=>{
  t.after(()=>{delete globalThis.window;delete globalThis.document;delete globalThis.ImageData})
  const motion=Object.assign(new EventTarget(),{matches:true})
  globalThis.window={matchMedia:()=>motion}
  globalThis.document=Object.assign(new EventTarget(),{
    createElement:()=>({remove(){},getContext:()=>({putImageData(){}})}),
  })
  globalThis.ImageData=class {}
  const change=matches=>{motion.matches=matches;motion.dispatchEvent(new Event('change'))}
  const hide=hidden=>{document.hidden=hidden;document.dispatchEvent(new Event('visibilitychange'))}
  const root={append(){},isConnected:true}
  const sampled=[]
  const ui={setFrameTime:(_,reduced)=>sampled.push(reduced),nextFrameDelay:()=>-1,
    memory:{buffer:new ArrayBuffer(8)},frame:()=>4}
  let wakes=0
  const view=createSurface({module:ui},root,undefined,()=>wakes++)
  const paint=()=>view.paint(1,1,1)
  const listeners=()=>[getEventListeners(motion,'change').length,getEventListeners(document,'visibilitychange').length]
  assert.deepEqual(listeners(),[0,0])
  paint()
  assert.deepEqual(listeners(),[1,1])
  change(false)
  assert.equal(wakes,1)
  paint()
  hide(true)
  change(true)
  assert.equal(wakes,1)
  hide(false)
  assert.equal(wakes,2)
  paint()
  hide(true)
  hide(false)
  root.isConnected=false
  change(false)
  assert.equal(wakes,2)
  root.isConnected=true
  paint()
  view.suspend()
  assert.deepEqual(listeners(),[0,0])
  change(true)
  assert.equal(wakes,2)
  paint()
  assert.deepEqual(listeners(),[1,1])
  change(false)
  assert.equal(wakes,3)
  paint()
  assert.deepEqual(sampled,[true,false,true,false,true,false])
  view.dispose()
  change(true)
  assert.equal(wakes,3)
  assert.deepEqual(listeners(),[0,0])
})
