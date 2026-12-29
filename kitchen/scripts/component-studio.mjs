// Exercise the published template itself through GPU UI, including hit testing.
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {join} from 'node:path'
import {surface} from '../../package/src/browser/gpu-ui/surface.js'
import {launch} from '../../package/src/browser/hop/guest.js'

export function checkStudio(module,html,css,assets){
  const guest=launch(module),handlers=[null],events=[],signals=new Map(),values=new Map()
  const {ui,copy}=surface(new WebAssembly.Module(readFileSync(join(assets,'ui.wasm'))),
    readFileSync(join(assets,'Roboto-Subset.ttf')),id=>events.push(handlers[id]),()=>{})
  for(const [,name] of html.matchAll(/on\w+=\{(\w+)\}/g)){
    handlers.push(name)
    assert.ok(ui.handler(...copy(name),handlers.length-1))
  }
  const buffer=ui.alloc(8192)
  function invoke(name){
    const fields=new Map()
    if(name!=='start')for(const id of ['guest','project','code','eventsList']){
      const n=ui.fieldValue(...copy(id),buffer,8192)
      fields.set(id,new Uint8Array(ui.memory.buffer,buffer,n).slice())
    }
    for(const c of guest(name,[],fields)){
      if(c.kind==='setValue')ui.setField(...copy(c.name),...copy(c.value))
      if(c.kind!=='signal')continue
      values.set(c.name,c.value)
      if(typeof c.value==='string')ui.textValue(...copy(c.name),...copy(c.value))
      else if(signals.has(c.name))ui.set(signals.get(c.name),c.value)
      else signals.set(c.name,ui.number(...copy(c.name),c.value))
    }
  }
  invoke('start')
  assert.ok(ui.mount(...copy(html),...copy(css)))
  let time=0
  function paint(w=900,h=650){
    ui.setFrameTime(++time,1)
    const p=ui.frame(w,h,1)
    assert.ok(p)
    return new Uint8Array(ui.memory.buffer,p,w*h*4).slice()
  }
  function bounds(q){
    const view=ui.findView(...copy(q)),p=view&&ui.viewBounds(view)
    assert.ok(p,q)
    return [...new Float32Array(ui.memory.buffer,p,4)]
  }
  function point(x,y){
    for(let i=0;i<3;i++)ui.pointerInput(i,x,y,0,0,0,0,++time)
  }
  function tap(q){
    const [x,y,w,h]=bounds(q)
    assert.ok(w>0&&h>0,q)
    point(x+w/2,y+h/2)
  }
  function click(q){
    tap(q)
    assert.ok(events.length,'no action at '+q)
    for(const name of events.splice(0))invoke(name)
    return paint()
  }
  const first=paint()
  const ink=click('#ink')
  assert.equal(values.get('isInk'),1)
  assert.notEqual(first[0],ink[0])
  click('#plus')
  assert.equal(values.get('seats'),3)
  click('#remind')
  assert.equal(values.get('notice'),'Reminder off')
  click('#motion')
  assert.equal(values.get('session'),'Motion')
  click('#preview')
  assert.equal(values.get('dialogHidden'),0)
  click('#close')
  assert.equal(values.get('dialogHidden'),1)
  click('#workspace')
  assert.equal(values.get('isWorkspace'),1)
  click('#project')
  assert.equal(values.get('selection'),'style.css')
  assert.equal(values.get('events'),'')
  click('#logs')
  assert.equal(values.get('events').split('\n').length,80)
  const initialEvents=values.get('events')
  click('#refresh')
  assert.notEqual(values.get('events'),initialEvents)
  assert.equal(values.get('detail'),'Run 2 · Updated timings')
  const [left,top]=bounds('#eventsList')
  function touch(kind,offset){
    ui.touchInput(kind,left+50,top+20+offset,0,0,0,0,++time)
    paint()
  }
  touch(1,0); touch(0,88); touch(4,88)
  assert.deepEqual(events,[])
  // Reaching the top during an ordinary pan never arms a pull.
  touch(1,0); touch(0,-18); touch(2,90)
  assert.deepEqual(events,[])
  touch(1,0); touch(0,88)
  assert.deepEqual(events,[])
  touch(2,88)
  assert.deepEqual(events,['refreshEvents'])
  invoke(events.pop())
  paint()
  assert.equal(values.get('detail'),'Run 3 · Updated timings')
  click('#nextPage')
  assert.ok(values.get('events').startsWith('81\t'))
  click('#eventsList')
  assert.match(values.get('detail'),/^Build /)
  click('#prevPage')
  assert.equal(values.get('position'),'1 of 25')
  const find=q=>ui.findView(...copy(q))
  const focused=q=>assert.equal(ui.focusedNode(),find(q),q)
  function cancel(){
    assert.deepEqual(events,['closeLogActions'])
    invoke(events.pop())
    paint()
    focused('#logActions')
    assert.equal(values.get('sheetHidden'),1)
    assert.equal(values.get('position'),'1 of 25')
  }
  function press(key){
    ui.patchKey(...copy(key),0,1)
    ui.patchKey(...copy(key),0,0)
  }
  click('#logActions')
  focused('#cancelSheet')
  press('Enter')
  cancel()
  click('#logActions')
  const [dx,dy,dw,dh]=bounds('#firstPage')
  for(const offset of [-21,0,21])
    assert.equal(ui.hitTest(dx+dw/2,dy+dh/2+offset),find('#firstPage'))
  tap('#firstPage')
  for(const type of [1,2])ui.touchInput(type,dx+dw/2,dy+dh/2,0,0,0,0,++time)
  ui.semanticAction(find('#firstPage'),0,0,0)
  assert.deepEqual(events,[]) // disabled for pointer, touch and assistive activation
  ui.semanticAction(find('#cancelSheet'),0,0,0)
  cancel()
  click('#logActions')
  point(3,3)
  cancel()
  click('#logActions')
  // A short viewport scrolls just the actions. Tab skips the disabled
  // first page, moves the focused row into view, and wraps to Cancel.
  paint(320,182)
  const cancelBounds=bounds('#cancelSheet')
  const [leftEdge,topEdge,width,height]=cancelBounds
  assert.ok(leftEdge>=0&&leftEdge+width<=320&&topEdge>0&&topEdge+height<182)
  for(const q of ['#lastPage','#clearLog','#cancelSheet']){
    press('Tab')
    paint(320,182)
    focused(q)
    assert.deepEqual(bounds('#cancelSheet'),cancelBounds)
    const [x,y,w,h]=bounds(q)
    assert.equal(ui.hitTest(x+w/2,y+h/2),find(q),q+' should be reachable')
  }
  press('Escape')
  cancel()
  click('#logActions')
  click('#lastPage')
  assert.equal(values.get('position'),'25 of 25')
  click('#logActions')
  tap('#lastPage')
  assert.deepEqual(events,[])
  click('#firstPage')
  assert.equal(values.get('position'),'1 of 25')
  click('#logActions')
  click('#clearLog')
  assert.equal(values.get('events'),'')
  click('#logActions')
  for(const q of ['#firstPage','#lastPage','#clearLog'])tap(q)
  assert.deepEqual(events,[])
  click('#cancelSheet')
  click('#refresh')
  assert.equal(values.get('events').split('\n').length,80)
  assert.equal(values.get('position'),'1 of 25')
  click('#forest')
  click('#controls')
  assert.equal(values.get('isForest'),1)
  assert.equal(values.get('seats'),3)
  assert.equal(values.get('session'),'Motion')
  paint(390,740)
  const [x,y,w,h]=bounds('.form')
  assert.ok(x>=0&&w+x<=391&&h>0&&bounds('.ticket')[1]>=y+h)
}
