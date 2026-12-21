import assert from 'node:assert/strict'
import {test} from 'node:test'
import {readFile} from 'node:fs/promises'
import {join} from 'node:path'
import {surface} from '../surface.js'
import {markdownImageTools} from './surface.js'

const kit = process.env.SPARK_BROWSER_OUT
test('visual Markdown image handles follow edits and remain local to the originating editor', {skip:!kit}, async () => {
  const module = await WebAssembly.compile(await readFile(join(kit,'ui.wasm')))
  const {ui,copy} = surface(module,await readFile(join(kit,'Roboto-Subset.ttf')),()=>{})
  const selector = '#note'
  const html = '<textarea id="note" markdown="visual" data-markdown-images></textarea>' +
    '<textarea id="other" markdown="visual" data-markdown-images></textarea>'
  const css = 'body{margin:0}textarea{display:block;width:420px;height:110px;padding:0;border:0;white-space:pre-wrap}'
  assert.ok(ui.mount(...copy(html),...copy(css)))
  const node = name => ui.findView(...copy(name))
  const id = node(selector)
  const token = '![🐇](https://example.invalid/image_(1).png "Diagram")'
  const text = 'α ' + token + '\n' + token + '\n![]()'
  const getText = () => {
    const [p,n] = new Uint32Array(ui.memory.buffer,ui.fieldInfo(id),2)
    return new TextDecoder().decode(new Uint8Array(ui.memory.buffer,p,n))
  }
  let repaints = 0, dead = false
  const panel = markdownImageTools({ui,copy,node,invalidate:()=>++repaints,disposed:()=>dead})
  const field = () => panel.markdownImages(selector)
  const bounds = handle => panel.markdownImageBounds(selector,handle)
  const state = (...args) => panel.setMarkdownImage(selector,...args)
  const draw = () => ui.frame(480,260,1)
  assert.ok(ui.loadField(id,...copy(text)))
  const [a,b,empty] = field() // synchronous with edits, before the first frame
  assert.equal(a.alt,'🐇')
  assert.equal(a.title,'Diagram')
  assert.equal(a.src,'https://example.invalid/image_(1).png')
  assert.equal(a.start,Buffer.byteLength('α '))
  assert.equal(a.end-a.start,Buffer.byteLength(token))
  assert.notEqual(a.occurrence,b.occurrence)
  assert.equal(empty.src,'')
  assert.equal(bounds(a),null)
  draw()
  const button = bounds(a).button
  assert.ok(button && button.w>0)
  assert.equal(bounds(empty).button,null)
  const hit = () => panel.markdownImageAt(selector,button.x+3,button.y+3)
  assert.equal(hit().occurrence,a.occurrence)
  assert.equal(panel.markdownImageAt(selector,bounds(a).x+1,button.y+3),null)
  assert.equal(panel.markdownImageAt(selector,NaN,0),null)
  assert.equal(panel.setMarkdownImage('#other',a,'loading'),false)
  assert.equal(state({...a},'loading'),false)
  assert.equal(state(a,'other'),false)
  assert.equal(state(a,'loaded',a.src),false)
  assert.equal(state(a,'loaded','slot:missing'),false)
  assert.equal(repaints,0)
  assert.equal(state(a,'loading'),true)
  draw()
  assert.equal(hit(),null)
  assert.equal(state(a,'failed'),true)
  draw()
  assert.equal(hit().occurrence,a.occurrence)
  assert.equal(state(a,'loading'),true)
  ui.focusNode(id)
  assert.ok(ui.setSelectionRange(id,0,0))
  assert.ok(ui.pasteText(...copy(token+'\n')))
  assert.equal(field()[1].occurrence,a.occurrence)
  assert.equal(field()[2].occurrence,b.occurrence)
  assert.notEqual(field()[0].occurrence,a.occurrence)
  const key = 'slot:markdown-host'
  const pixels = new Uint8Array(key.length+40*20*4)
  pixels.set(new TextEncoder().encode(key))
  for(let i=key.length;i<pixels.length;i+=4) pixels.set([1,202,63,255],i)
  assert.ok(ui.setImage(...copy(pixels),key.length,40,20))
  assert.equal(state(a,'loaded',key),true)
  const p = draw()
  const loaded = bounds(a)
  assert.equal(loaded.w,40)
  assert.equal(loaded.h,20)
  assert.equal(loaded.button,null)
  const center = (Math.floor(loaded.y+10)*480+Math.floor(loaded.x+20))*4
  assert.deepEqual([...new Uint8Array(ui.memory.buffer,p+center,4)],[1,202,63,255])
  assert.ok(bounds(b).button)
  assert.equal(getText(),token+'\n'+text)
  assert.equal(repaints,4)
  assert.ok(ui.markdownMode(id,0))
  assert.deepEqual(field(),[])
  assert.equal(state(a,'failed'),false)
  assert.ok(ui.markdownMode(id,2))
  assert.equal(bounds(a),null)
  assert.notEqual(field()[1].occurrence,a.occurrence)
  assert.equal(state(a,'loaded',key),false)
  ui.removeImage(...copy(key))
  const before = '**Header** and [a link](https://hidden.invalid) '
  const source = before + token
  assert.ok(ui.loadField(id,...copy(source)))
  ui.focusNode(id)
  const [original] = field()
  assert.equal(state(original,'loading'),true)
  assert.ok(ui.setSelectionRange(id,Buffer.byteLength(source),0))
  const [ptr,len] = new Uint32Array(ui.memory.buffer,ui.selectionBytes(),2)
  const clipboard = new TextDecoder().decode(new Uint8Array(ui.memory.buffer,ptr,len))
  ui.clearSelectionBytes()
  assert.equal(clipboard,'Header and a link ' + token)
  assert.ok(ui.setSelectionRange(id,Buffer.byteLength(source),Buffer.byteLength(before)))
  assert.ok(ui.pasteText(...copy(token)))
  assert.equal(getText(),source)
  assert.notEqual(field()[0].occurrence,original.occurrence)
  assert.equal(state(original,'failed'),false)
  dead = true
  assert.deepEqual(field(),[])
  assert.equal(hit(),null)
  assert.equal(bounds(b),null)
  assert.equal(state(b,'loading'),false)
})
