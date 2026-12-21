import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import test from 'node:test'
import {surface} from '../surface.js'
import {FileTree,fileTreeView,treeEvent} from './tree.js'

// Run the compiled template controller, real hit testing and CPU rasterizer.
// An explicit artifact path keeps this independent of any application kit.
const wasm=new WebAssembly.Module(readFileSync(
  process.argv[2] ?? (process.env.SPARK_BROWSER_OUT ? process.env.SPARK_BROWSER_OUT+'/ui.wasm' : new URL('../../../ui-core/zig-out/browser/ui.wasm',import.meta.url))))
const font=readFileSync(new URL('./JetBrainsMono-Regular.ttf',import.meta.url))

function fixture(tag,rows,{attrs='',height=60,rowHeight=20,css=''}={}){
  const events=[]
  const {ui,copy}=surface(wasm,font,handler=>events.push({handler,event:treeEvent(ui)}),()=>{})
  const find=selector=>ui.findView(...copy(selector))
  const snapshot=text=>assert.ok(ui.textValue(...copy('items'),...copy(text)))
  snapshot(rows)
  for(const [i,name] of ['changed','menu','dropped'].entries())assert.ok(ui.handler(...copy(name),i+1))
  assert.ok(ui.mount(...copy('<'+tag+' id="tree" rows={items} row-height="'+rowHeight+'" '+attrs+
    ' onchange={changed} oncontextmenu={menu} ondrop={dropped}></'+tag+'>'),
    ...copy('body{margin:0;background:white}#tree{width:180px;height:'+height+'px}'+css)))
  const id=find('#tree')
  assert.ok(id)
  function paint(){
    const p=ui.frame(256,200,1)
    assert.ok(p)
    return new Uint32Array(ui.memory.buffer,p,256*200)
  }
  function value(){
    const [p,n]=new Uint32Array(ui.memory.buffer,ui.fieldInfo(id),2)
    return new TextDecoder().decode(new Uint8Array(ui.memory.buffer,p,n))
  }
  function bounds(node){
    const p=ui.viewBounds(node)
    assert.ok(p)
    return Array.from(new Float32Array(ui.memory.buffer,p,4))
  }
  function key(k){
    ui.patchKey(...copy(k),0,1)
    ui.patchKey(...copy(k),0,0)
    paint()
  }
  let time=0
  function pointer(kind,y,x=40,alt=false){
    ui.pointerInput(kind,x,y,false,false,alt,false,++time)
  }
  function change(key,activation=0){
    assert.equal(value(),key)
    const records=events.splice(0)
    assert.equal(records.length,1)
    const {handler,event}=records[0]
    assert.equal(handler,1)
    assert.equal(event.type,'change')
    assert.equal(event.value,key)
    assert.equal(event.detail,activation)
    assert.equal(event.dragKey,'')
    assert.equal(event.currentTarget,id)
    assert.equal(treeEvent(ui),null,'an unwound callback cannot expose stale data')
  }
  paint()
  return {ui,copy,find,snapshot,id,events,paint,value,bounds,key,pointer,change}
}

test('virtual list recycles fixed-height slots without activating replacement rows',()=>{
  const rows=Array.from({length:10001},(_,i)=>'r'+i+'\t'+(i===0?'<img src="literal">':'Row '+i)).join('\n')
  const list=fixture('virtual-list',rows,{css:'.eb-row{padding:3px;border:1px solid gray;display:block}'})
  const {ui,id,find,bounds,paint,events,snapshot,pointer,key,change,value}=list
  const first=ui.hitTest(45,9), second=ui.hitTest(45,20)
  assert.equal(find('img'),0,'a label must remain text')
  assert.equal(second,find('[aria-label="Row 1"]'))
  assert.equal(bounds(second)[1]-bounds(first)[1],20)
  assert.equal(find('[aria-label="Row 4"]'),0,'only one overscan slot')
  pointer(1,9)
  ui.wheelAt(45,9,0,40,false)
  paint()
  assert.equal(first,ui.hitTest(45,9))
  assert.equal(first,find('[aria-label="Row 2"]'))
  pointer(2,9)
  paint()
  assert.deepEqual(events,[])
  assert.equal(value(),'')
  ui.focusNode(id)
  key('ArrowDown')
  change('r2')
  key('PageDown')
  change('r5')
  key('End')
  change('r10000')
  assert.equal(ui.hitTest(45,52),find('[aria-label="Row 10000"]'))
  key('Home')
  change('r0')
  pointer(1,9)
  snapshot('new\tNew row')
  paint()
  pointer(2,9)
  paint()
  assert.deepEqual(events,[])
  assert.equal(value(),'')
  assert.equal(ui.hitTest(45,35),id)
  assert.equal(find('[hidden][aria-selected]'),0)
  pointer(1,9)
  pointer(2,9)
  paint()
  change('new',1)
})

test('lazy tree keyboard navigation agrees with the host FileTree model',()=>{
  const closed='root\t-\tProject\n\tart\t+\tArt\n\tfile\t<svg>literal\nend\tReadme'
  const {ui,id,find,events,snapshot,key,change,value}=fixture('file-tree',closed,{attrs:'lazy',height:100})
  const model=new FileTree()
  const rows=[{id:'root',depth:0,directory:true,expanded:true},{id:'art',depth:1,directory:true},
    {id:'file',depth:1},{id:'end',depth:0}]
  model.setRows(rows)
  model.render(5)
  ui.focusNode(id)
  function move(k,activation=0){
    assert.ok(model.key(k))
    key(k)
    change(model.selectedId,activation)
  }
  move('Home')
  move('ArrowRight')
  move('ArrowRight',1)
  assert.ok(find('[aria-expanded="false"]'))
  assert.equal(find('svg'),0)
  snapshot(closed.replace('+\tArt','-\tArt\n\t\tπ\tPicture'))
  model.setRows([rows[0],{...rows[1],expanded:true},{id:'π',depth:2},...rows.slice(2)])
  // The host owns the lazy response. A new frame must observe it.
  assert.ok(ui.frame(256,200,1))
  move('ArrowRight')
  assert.equal(value(),'π')
  move('ArrowLeft')
  move('ArrowLeft',1)
  assert.equal(ui.contextMenuAt(50,67),1)
  assert.equal(events.length,1)
  const {event}=events.shift()
  assert.equal(event.type,'contextmenu')
  assert.equal(event.button,2)
  assert.equal(event.value,'file')
  assert.equal(value(),'art')
})

test('tree drops report the real source, target, modifiers and outside releases once',()=>{
  const rows='α\tAlpha\nb\tBeta'
  const {ui,id,find,pointer,paint,key,events,value,snapshot}=fixture('file-tree',rows,
    {attrs:'external-drop',height:90,css:'.eb-row[data-drop-target]{background:#ff0000}'})
  const pixel=()=>paint()[30*256+145]
  const background=pixel()
  pointer(1,10)
  pointer(0,30)
  assert.notEqual(pixel(),background)
  assert.equal(find('[data-drop-target]'),ui.hitTest(40,30))
  pointer(2,30,40,true)
  paint()
  assert.equal(find('[data-drop-target]'),0)
  assert.equal(events.length,1)
  const drop=events.shift().event
  assert.deepEqual(drop,{type:'drop',value:'b',dragKey:'α',externalDrop:false,detail:0,
    x:40,y:30,button:0,mods:4,target:id,currentTarget:id})
  for(const x of [35,195]){
    pointer(1,10)
    pointer(2,70,x)
    assert.equal(events.length,1)
    const event=events.shift().event
    assert.equal(event.dragKey,'α')
    assert.equal(event.value,'')
    assert.equal(event.x,x)
    assert.equal(event.externalDrop,x>180)
  }
  pointer(1,10)
  pointer(0,30)
  key('Escape')
  pointer(2,30)
  pointer(1,10)
  pointer(0,30)
  pointer(2,10)
  pointer(1,10)
  snapshot('new\tReplacement')
  paint()
  pointer(2,70,195)
  assert.deepEqual(events,[])
  assert.equal(value(),'')
  assert.equal(treeEvent(ui),null)
})

test('private template controls never expose row keys through the optional extension',()=>{
  const {ui,pointer,events}=fixture('file-tree','secret\tHidden\nnext\tOther',{attrs:'data-private'})
  pointer(1,10)
  pointer(2,30)
  ui.contextMenuAt(45,30)
  assert.deepEqual(events,[{handler:3,event:null},{handler:2,event:null}])
  assert.equal(treeEvent({}),null,'older engines need no extension')
})

test('DSP1 keeps the original event layout and exposes tree fields only while dispatching',()=>{
  const calls=[]
  const decoder=new TextDecoder()
  const {ui,copy}=surface(wasm,font,id=>{
    const ptr=ui.patchEvent()
    assert.ok(ptr)
    const buf=ui.memory.buffer
    const [v,n,k,m,mods,x,y,button,target,currentTarget,t,l]=new Int32Array(buf,ptr,12)
    const text=(p,len)=>decoder.decode(new Uint8Array(buf,p,len))
    calls.push({id,value:text(v,n),key:text(k,m),mods,x,y,button,target,currentTarget,
      name:text(t,l),tree:treeEvent(ui)})
    ui.patchResult(1)
  },()=>{})
  assert.ok(ui.mount(...copy(''),...copy('body{margin:0}file-tree{height:65px;width:150px}button{width:100px;height:30px}')))
  function patch(...ops){
    const bytes=[]
    const word=n=>bytes.push(n&255,n>>>8&255,n>>>16&255,n>>>24)
    word(0x31505344)
    word(0)
    word(ops.length)
    for(const field of ops.flat()){
      if(typeof field==='number')word(field)
      else{
        const data=new TextEncoder().encode(field)
        word(data.length)
        bytes.push(...data)
      }
    }
    const packet=Uint8Array.from(bytes)
    new DataView(packet.buffer).setUint32(4,bytes.length,true)
    assert.ok(ui.applyPatch(...copy(packet)))
    assert.ok(ui.frame(220,130,1))
  }
  patch([1,1,'file-tree'],[3,1,0,0],[6,1,'rows','κ\tΚάππα\nb\tBeta'],
    [8,1,'drop',41],[8,1,'change',42],[8,1,'contextmenu',43],
    [1,2,'button'],[3,2,0,0],[8,2,'click',44])
  const id=ui.findView(...copy('file-tree'))
  ui.input(1,10,8)
  ui.pointerInput(2,10,35,false,true,false,false,1)
  const {tree,...legacy}=calls.shift()
  assert.deepEqual(legacy,{id:41,value:'b',key:'',mods:2,x:10,y:35,button:0,target:id,currentTarget:id,name:'drop'})
  assert.equal(tree.dragKey,'κ')
  assert.equal(tree.externalDrop,false)
  assert.equal(ui.contextMenuAt(25,10),1)
  assert.equal(calls.shift().tree.value,'κ')
  ui.input(1,25,10)
  ui.input(2,25,10)
  assert.equal(calls.shift().tree.detail,1)
  ui.input(1,25,78)
  ui.input(2,25,78)
  assert.equal(calls.length,1)
  assert.equal(calls[0].id,44)
  assert.equal(calls[0].tree,null)
  assert.equal(treeEvent(ui),null)
  patch([6,1,'data-private',''])
  calls.length=0
  ui.input(1,25,10)
  ui.input(2,25,35)
  ui.contextMenuAt(25,35)
  assert.deepEqual(calls.map(({id,value,tree})=>[id,value,tree]),[[41,'',null],[43,'',null]])
})

test('public fileTreeView actions use rendered bounds and consume only the visible slot',()=>{
  const calls=[],handlers=[null],numbers=new Map()
  const {ui,copy}=surface(wasm,font,id=>handlers[id](),()=>{})
  const view=fileTreeView('example',{slots:3,rowHeight:24,
    onAction:r=>calls.push(['action',r.id]),
    onOpen:r=>calls.push(['open',r.id]),
    onContext:r=>calls.push(['menu',r.id]),
    onDrop:(s,t,{copy})=>calls.push(['drop',s.id,t.id,copy])})
  const find=selector=>ui.findView(...copy(selector))
  const host={
    set(name,value){
      if(typeof value==='string')assert.ok(ui.textValue(...copy(name),...copy(value)))
      else if(numbers.has(name))ui.set(numbers.get(name),Number(value))
      else numbers.set(name,ui.number(...copy(name),Number(value)))
    },
    bounds(selector){
      const p=ui.viewBounds(find(selector))
      assert.ok(p,selector)
      return Array.from(new Float32Array(ui.memory.buffer,p,4))
    },
  }
  for(const [name,handler] of Object.entries(view.actions))assert.ok(ui.handler(...copy(name),handlers.push(handler)-1))
  for(const [name,value] of Object.entries(view.values))host.set(name,value)
  assert.ok(ui.mount(...copy(view.html),...copy(view.css+'body{margin:0}#example{width:220px;height:72px}')))
  const rows=['one','two','three','four'].map(id=>({id,label:'<img>'+id,depth:0,actionLabel:'Pin '+id}))
  function paint(){
    view.render(host,72)
    assert.ok(ui.frame(230,100,1))
  }
  view.tree.setRows(rows)
  paint()
  assert.equal(find('img'),0)
  const button=host.bounds('[aria-label="Pin one"]')
  const x=button[0]+button[2]/2,y=button[1]+button[3]/2
  ui.input(1,x,y)
  ui.input(2,x,y)
  assert.equal(ui.contextMenuAt(45,36),1)
  assert.deepEqual(calls,[['action','one'],['menu','two']])
  assert.equal(view.tree.selectedId,null)
  assert.ok(view.tree.scroll(24))
  paint()
  assert.equal(find('[aria-label="Pin one"]'),0)
  assert.ok(view.pointer('pointerdown',45,12,{}))
  assert.ok(view.pointer('pointerup',45,36,{altKey:true}))
  assert.deepEqual(calls.at(-1),['drop','two','three',true])
  assert.ok(view.pointer('pointerdown',45,12,{}))
  assert.ok(view.pointer('pointerup',45,12,{}))
  assert.deepEqual(calls.at(-1),['open','two'])
  assert.equal(view.tree.selectedId,'two')
  view.dispose()
})

test('padded list reveals the last row while keeping the clipped leading row painted',()=>{
  const rows=Array.from({length:8},(_,i)=>i+'\tItem '+i).join('\n')
  const {ui,id,key,change,find,bounds}=fixture('virtual-list',rows,
    {height:76,css:'#tree{box-sizing:border-box;padding:7px 0 9px}'})
  ui.focusNode(id)
  key('End')
  change('7')
  const last=find('[aria-label="Item 7"]')
  assert.ok(last)
  assert.equal(bounds(last)[1]+bounds(last)[3],67)
  const clipped=find('[aria-label="Item 4"]')
  assert.ok(clipped)
  assert.equal(ui.hitTest(48,3),clipped)
  assert.equal(ui.hitTest(48,9),find('[aria-label="Item 5"]'))
})
