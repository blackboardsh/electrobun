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
