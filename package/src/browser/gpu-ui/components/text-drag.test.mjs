import assert from 'node:assert/strict'
import test from 'node:test'
import {mountTextDrag} from './text-drag.js'

// Keep the rejection cases independent of a browser. No drag image, system
// clipboard or DataTransfer operation should be reached on any of these paths.
function fixture(){
  const root={removeAttribute(key){delete this[key]}}
  const press={target:root,isTrusted:true,isPrimary:true,button:0,pointerType:'mouse',pointerId:3}
  const handlers={}
  const ui={canDragText:()=>true,startTextDrag:()=>true}
  const drag=mountTextDrag(root,ui,(name,fn)=>handlers[name]=fn,()=>{},assert.fail,assert.fail)
  function start(extra={}){
    const e={target:root,isTrusted:true,dataTransfer:new Proxy({},{get:assert.fail,set:assert.fail}),
      stopPropagation(){},preventDefault(){this.canceled=true},...extra}
    handlers.dragstart(e)
    assert.equal(e.canceled,true)
    assert.equal(drag.armed,false)
    assert.equal(root.draggable,undefined)
  }
  return {drag,root,press,ui,start}
}

test('only a trusted primary mouse press on the marked surface arms text export',()=>{
  const {drag,root,press,ui}=fixture()
  for(const patch of [{isTrusted:false},{isPrimary:false},{button:2},{pointerType:'touch'},
    {pointerType:'pen'},{target:{tagName:'INPUT',parentNode:root}},{target:{tagName:'CANVAS',parentNode:{}}}]){
    drag.arm({...press,...patch})
    assert.equal(drag.armed,false)
  }
  drag.arm({...press,target:{tagName:'CANVAS',parentNode:root}})
  assert.equal(root.draggable,true)
  ui.canDragText=()=>false
  drag.arm(press)
  assert.equal(drag.armed,false)
  assert.equal(root.draggable,undefined)
})

test('canceled, revoked and vetoed text offers cannot reach a later drag',()=>{
  const {drag,press,start,ui}=fixture()
  drag.arm(press)
  drag.provide('/old','copy')
  drag.reset()
  drag.provide('/late','copy')
  drag.arm(press)
  start()
  drag.arm(press)
  drag.provide('/revoked','copy')
  ui.canDragText=()=>false
  start()
  ui.canDragText=()=>true
  ui.startTextDrag=()=>false
  drag.arm(press)
  drag.provide('/veto','copyMove')
  start()
  ui.startTextDrag=()=>true
  drag.arm(press)
  start()
})

test('untrusted starts, unsupported operations and malformed offers fail closed',()=>{
  const {drag,press,start}=fixture()
  for(const extra of [{isTrusted:false},{dataTransfer:null},{defaultPrevented:true}]){
    drag.arm(press)
    drag.provide('/candidate','copy')
    start(extra)
  }
  for(const [text,mode] of [['/path','move'],['/path','link'],['','copy'],['a\0b','copy'],['a'.repeat(65537),'copy']]){
    drag.arm(press)
    drag.provide(text,mode)
    start()
  }
})
