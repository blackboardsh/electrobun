import {test} from 'node:test'
import assert from 'node:assert/strict'
import {createHostOverlays} from './overlays.js'

test('native and DOM slots use identical local visibility after clipping and teardown',()=>{
  const buffer=new ArrayBuffer(4096)
  const bounds=new Float32Array(buffer,16,4)
  const mask=new Float32Array(buffer,32)
  const ui={memory:{buffer},viewBounds:n=>n&&16,overlayRects:n=>n&&32}
  const host={style:{position:'relative'},append(el){el.parentNode=this}}
  const slot={hidden:true,style:{},remove(){this.parentNode=null}}
  const overlays=createHostOverlays(host,ui,id=>id==='guest'?1:0)
  bounds.set([12.5,25,200,100])
  mask.set([4,0,0,0, -20,-50,500,95, 92.5,45,500,500, 400,400,20,20, NaN,0,200,200])
  const actual=overlays.geometry('guest')
  assert.deepEqual(actual,{x:12.5,y:25,width:200,height:100,rects:[
    {x:0,y:0,width:200,height:20},{x:80,y:20,width:120,height:80}
  ]})
  assert.ok(overlays.place('guest',slot))
  assert.equal(slot.style.clipPath,'path("M0 0H200V20H0ZM80 20H200V100H80Z")')
  assert.equal(slot.hidden,false)
  overlays.finish()
  mask.fill(0)
  assert.equal(overlays.place('guest',slot),false)
  overlays.finish()
  assert.equal(slot.hidden,true)
  assert.equal(actual.rects[1].width,120,'geometry cannot alias scratch memory')
  assert.equal(overlays.geometry('other'),null)
  for(const count of [0,128,-1,1.5,NaN]){
    mask[0]=count
    assert.equal(overlays.geometry('guest'),null)
  }
  mask.set([1,0,0,0,12.5,25,200,100])
  assert.ok(overlays.place('guest',slot))
  overlays.dispose()
  assert.equal(slot.parentNode,null)
  assert.equal(overlays.geometry('guest'),null)
})

test('only inert surfaces may omit a selected backdrop while keeping the foreground clip',()=>{
  const buffer=new ArrayBuffer(256)
  new Float32Array(buffer,16,4).set([10,20,300,200])
  new Float32Array(buffer,32).set([1,0,0,0,110,20,200,200])
  const host={style:{position:'relative'},append(el){el.parentNode=this}}
  const slot={style:{},remove(){}}
  const ui={memory:{buffer},viewBounds:n=>n&&16,overlayRects:()=>0,
    overlayRectsBehind:(n,backdrop)=>n===1 && backdrop===2 ? 32 : 0}
  const overlays=createHostOverlays(host,ui,id=>({surface:1,shade:2}[id]||0))
  assert.equal(overlays.geometry('surface'),null)
  assert.equal(overlays.place('surface',slot,'shade'),false)
  slot.inert=true
  assert.equal(overlays.place('surface',slot,'shade'),false)
  slot.style.pointerEvents='none'
  assert.equal(overlays.place('surface',slot,'missing'),false)
  assert.equal(overlays.place('surface',slot,'shade'),true)
  assert.equal(slot.style.clipPath,'path("M100 0H300V200H100Z")')
  assert.equal(overlays.geometry('surface'),null)
  overlays.dispose()
})
