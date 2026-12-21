import assert from 'node:assert/strict'
import test from 'node:test'
import {FileTree, VirtualList, fileTreeView} from './tree.js'

function row(id, depth = 0, directory = false, expanded = false) {
  return {id, label: id, depth, directory, expanded}
}

test('fixed slots accumulate fractional scrolling and discard overscroll', () => {
  let changes = 0
  const list = new VirtualList({rowHeight: 20, onChange: () => changes++})
  list.setRows(['a', 'b', 'c', 'd'])
  assert.deepEqual(list.render(2), ['a','b'])
  assert.equal(list.scroll(-11), false)
  assert.equal(list.scroll(19.5), false)
  assert.equal(list.scroll(.5), true)
  assert.deepEqual(list.render(), ['b','c'])
  assert.equal(list.scroll(2065), true)
  assert.deepEqual(list.render(), ['c','d'])
  assert.equal(list.scroll(-20), true)
  assert.equal(changes, 4)
  assert.equal(list.reveal(0), true)
  assert.equal(list.reveal(4), false)
  assert.equal(list.reveal(3), true)
  assert.deepEqual(list.render(4), ['a','b','c','d'])
  assert.throws(() => list.render(-1))
  assert.throws(() => new VirtualList({rowHeight:0}))
})

test('100,001 rows only materialize the requested slot labels', () => {
  let reads = 0
  const rows = Array.from({length:100001}, (_,i) => ({
    id:String(i), depth:0, directory:false, expanded:false,
    get label() { reads++; return String(i) },
  }))
  const tree = new FileTree()
  tree.setRows(rows)
  tree.render(20)
  tree.key('End')
  assert.equal(tree.offset, 99981)
  assert.equal(tree.render()[19].selected,true)
  assert.equal(reads,40)
  tree.key('PageUp')
  assert.equal(tree.selectedId,'99980')
  tree.key('PageDown')
  assert.equal(tree.selectedId,'100000')
  tree.key('Home')
  tree.key('ArrowDown')
  assert.equal(tree.selectedId,'1')
  tree.key('ArrowUp')
  assert.equal(tree.selectedId,'0')
  assert.equal(tree.key('Tab'),false)
})

test('directory state is controlled, arrow navigation follows visible parents', () => {
  const events = []
  const root = row('src',0,true)
  const tree = new FileTree({
    onOpen: file => events.push(file.id),
    onExpand: (entry, expanded) => {
      events.push([entry.id,expanded])
      tree.setRows(expanded ? [{...entry,expanded},row('main',1)] : [root])
    },
  })
  tree.setRows([root])
  tree.render(2)
  tree.key('ArrowDown')
  tree.key('ArrowRight')
  assert.equal(root.expanded,false)
  tree.key('ArrowRight')
  tree.key('Enter')
  tree.key('ArrowLeft')
  assert.equal(tree.selectedId,'src')
  tree.key('ArrowLeft')
  assert.deepEqual(events,[['src',true],'main',['src',false]])
  assert.equal(tree.activate(1),false)
  tree.activate(0)
  tree.activate(1)
  assert.equal(events.at(-1),'main')
  tree.setRows([root])
  assert.equal(tree.selectedId,'src')
})

test('selection and scroll anchor survive insertion, resize and removal', () => {
  const tree = new FileTree()
  tree.setRows([row('a'),row('b'),row('c')])
  tree.render(2)
  tree.select('c')
  tree.setRows([row('new'),...tree.rows])
  assert.equal(tree.offset,2)
  assert.equal(tree.render()[1].id,'c')
  assert.equal(tree.activate(-1),false)
  assert.equal(tree.activate(2),false)
  assert.equal(tree.activate(.5),false)
  assert.throws(() => tree.setRows([row('x'),row('x')]))
  assert.equal(tree.selectedId,'c')
  tree.setRows([])
  assert.equal(tree.selectedId,null)
  assert.equal(tree.offset,0)
  assert.equal(tree.select('c'),false)
  assert.equal(tree.key('End'),false)
  assert.deepEqual(tree.render(0),[])
})

test('optional row actions follow the painted item across recycling',()=>{
  const actions=[],values={}
  const view=fileTreeView('test',{slots:1,rowHeight:24,onAction:item=>actions.push(item.id)})
  const render=()=>view.render({set:(k,v)=>{values[k]=v}},24)
  view.tree.setRows([{...row('a'),actionLabel:'Start'},row('b'),{...row('c'),actionLabel:'<Edit>'}])
  render()
  view.actions.test0Action()
  view.tree.scroll(24)
  render()
  assert.equal(values.test0NoAction,1)
  view.actions.test0Action()
  view.tree.scroll(24)
  view.actions.test0Action()
  render()
  assert.equal(values.test0Text,'<Edit>')
  assert.ok(!view.html.includes('<Edit>'))
  view.actions.test0Action()
  view.tree.setRows([{...row('d'),actionLabel:'Start'}])
  view.actions.test0Action()
  assert.deepEqual(actions,['a','c'])
})

test('context actions target the painted row without activating it',()=>{
  assert.doesNotMatch(fileTreeView('plain').html,/oncontextmenu/)
  for (const onAction of [undefined,assert.fail]) {
    const menus=[]
    const view=fileTreeView('files',{slots:1,rowHeight:24,onAction,
      onOpen:assert.fail,onExpand:assert.fail,onContext:item=>menus.push(item.id)})
    assert.equal(view.html.match(/oncontextmenu=\{files0Context\}/g)?.length,1)
    const render=()=>view.render({set(){}},24)
    view.tree.setRows([row('src',0,true),row('readme')])
    render()
    view.actions.files0Context()
    view.tree.scroll(24)
    view.actions.files0Context()
    render()
    view.actions.files0Context()
    assert.deepEqual(menus,['src','readme'])
    assert.equal(view.tree.selectedId,null)
  }
})

const kit=process.env.SPARK_BROWSER_OUT
test('surface consumes only handled menu requests and keeps primary clicks separate',{skip:!kit},async()=>{
  const {readFile}=await import('node:fs/promises')
  const {join}=await import('node:path')
  const {surface}=await import('../surface.js')
  const module=await WebAssembly.compile(await readFile(join(kit,'ui.wasm')))
  const calls=[]
  const {ui,copy}=surface(module,await readFile(join(kit,'Roboto-Subset.ttf')),id=>calls.push(id))
  assert.ok(ui.handler(...copy('menu'),1))
  assert.ok(ui.handler(...copy('open'),2))
  assert.ok(ui.mount(...copy('<button oncontextmenu={menu} onclick={open}>File</button>'),...copy('button{width:90px;height:24px}')))
  assert.ok(ui.frame(200,100,1))
  assert.equal(ui.contextMenuAt(180,80),0)
  assert.equal(ui.contextMenuAt(32,16),1)
  assert.deepEqual(calls,[1])
  ui.input(1,32,16)
  ui.input(2,32,16)
  assert.deepEqual(calls,[1,2])
})

function dragFixture(){
  const values={}, drops=[], clicks=[]
  const view=fileTreeView('files',{
    slots:3,rowHeight:24,onAction:assert.fail,
    onOpen:r=>clicks.push(r.id),onExpand:r=>clicks.push(r.id),
    canDrag:r=>r.id!=='root',canDrop:(_,r)=>r.directory,
    onDrop:(source,target,{copy})=>drops.push([source.id,target.id,copy]),
  })
  const host={
    set:(key,value)=>values[key]=value,
    bounds:selector=>selector==='#files' ? [10,30,160,72] : [10,30+24*Number(selector.slice(9)),125,24],
  }
  const render=()=>view.render(host,72)
  view.tree.onChange=render
  view.tree.setRows([row('a'),row('b'),row('root',0,true),row('next',0,true)])
  return {view,values,drops,clicks,point:(event,y,x=50,mods={})=>
    view.pointer('pointer'+event,x,y,{ctrlKey:false,altKey:false,...mods})}
}

test('drag tracks only the main button, highlights valid targets and suppresses activation',()=>{
  const {view,values,drops,clicks,point}=dragFixture()
  assert.equal(point('down',34,152),false)
  assert.equal(point('down',84),false)
  assert.equal(point('down',34),true)
  point('up',35)
  assert.deepEqual(clicks,['a'])
  for (const mods of [{},{ctrlKey:true},{altKey:true}]) {
    point('down',63)
    point('move',43)
    assert.ok(!values.files0Drop)
    point('move',85)
    assert.equal(values.files2Drop,1)
    point('up',85,50,mods)
    assert.equal(values.files2Drop,0)
  }
  assert.deepEqual(drops,[['b','root',false],['b','root',true],['b','root',true]])
  assert.deepEqual(clicks,['a'])
  assert.equal(view.tree.selectedId,'a')
  view.dispose()
})

test('drag cancels on lost pointer or stale source and never clicks after returning',()=>{
  const {point,view,drops,clicks}=dragFixture()
  for (const reason of ['leave','cancel']) {
    point('down',34)
    point('move',85)
    point(reason,85)
    point('up',85)
  }
  point('down',34)
  point('move',85)
  point('up',34)
  point('down',34)
  point('move',85)
  view.tree.setRows(view.tree.rows.map(r=>({...r})))
  point('up',85)
  assert.deepEqual(drops,[])
  assert.deepEqual(clicks,[])
  view.dispose()
})

test('edge scroll keeps source identity and disposal stops scrolling',t=>{
  t.mock.timers.enable({apis:['setTimeout']})
  const {point,view,drops}=dragFixture()
  point('down',34)
  point('move',99)
  t.mock.timers.tick(100)
  assert.equal(view.tree.offset,1)
  point('up',99)
  assert.deepEqual(drops,[['a','next',false]])
  point('down',85)
  point('move',34)
  view.dispose()
  t.mock.timers.tick(500)
  assert.equal(view.tree.offset,1)
})

test('decorated slots retain labels, depth, icon and disclosure across recycling', () => {
  const treeView=fileTreeView('nodes',{slots:1,rowHeight:25,icon:r=>'asset:'+r.label})
  const output={}
  const host={set:(k,v)=>{output[k]=v}}
  treeView.tree.setRows([row('folder',0,true,true),row('leaf',1)])
  treeView.render(host,25)
  assert.equal(output.nodes0Expanded,1)
  assert.equal(output.nodes0Name,'folder')
  assert.equal(output.nodes0Icon,'asset:folder')
  treeView.tree.scroll(25)
  treeView.render(host,25)
  assert.equal(output.nodes0Expanded,0)
  assert.equal(output.nodes0Name,'leaf')
  assert.equal(output.nodes0Icon,'asset:leaf')
  assert.equal(output.nodes0Indent,'width:16px')
  assert.equal(output.nodes0.trim(),'leaf')
})

test('secondary row controls cannot act on a replacement entry before repaint', () => {
  const edits=[]
  const view=fileTreeView('projects',{slots:1,rowHeight:23,onAction(){},onSecondary:r=>edits.push(r.id)})
  const project=id=>({...row(id,0,true),actionLabel:'More',secondaryLabel:'Edit '+id,secondaryIcon:'edit'})
  view.tree.setRows([project('a')])
  view.render({set(){}},23)
  view.actions.projects0Secondary()
  view.tree.setRows([project('b')])
  view.actions.projects0Secondary()
  assert.deepEqual(edits,['a'])
  view.render({set(){}},23)
  view.actions.projects0Secondary()
  assert.deepEqual(edits,['a','b'])
})
