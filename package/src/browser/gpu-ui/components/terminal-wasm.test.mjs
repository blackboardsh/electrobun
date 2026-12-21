// Render the public terminalView into the same compiled engine as Spark.
// No shell, account, browser automation or application-specific adapter.
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {surface} from '../surface.js'
import {terminalView} from './terminal.js'

const wasm=new WebAssembly.Module(readFileSync(process.argv[2]??(process.env.SPARK_BROWSER_OUT ? process.env.SPARK_BROWSER_OUT+'/ui.wasm' : new URL('../../../ui-core/zig-out/browser/ui.wasm',import.meta.url))))
const font=readFileSync(new URL('./JetBrainsMono-Regular.ttf',import.meta.url))
const {ui,copy}=surface(wasm,font,()=>{},()=>{})
const left=terminalView('left',{cols:20,rows:4})
const right=terminalView('right',{cols:20,rows:4})
const html=left.html+right.html
const css=left.css+'body{margin:0}textarea.terminal-screen{position:absolute;top:8px;width:180px;height:72px}#left{left:8px}#right{right:8px}'
assert.ok(ui.mount(...copy(html),...copy(css)))
const node=selector=>ui.findView(...copy(selector))
let uploads=0
const host={ui,node,
  viewport(selector,text,runs){
    uploads++
    const bytes=new Uint8Array(Int32Array.from(runs).buffer)
    assert.ok(ui.setTextViewport(node(selector),...copy(text),...copy(bytes)))
  }
}
const decode=(ptr,len)=>new TextDecoder().decode(new Uint8Array(ui.memory.buffer,ptr,len))
const field=id=>decode(...new Uint32Array(ui.memory.buffer,ui.fieldInfo(id),2))
const selection=()=>{
  const ptr=ui.selectionBytes()
  return ptr?decode(...new Uint32Array(ui.memory.buffer,ptr,2)):''
}
function paint(width=400){
  const ptr=ui.frame(width,96,1)
  assert.ok(ptr)
  return new Uint8Array(ui.memory.buffer,ptr,width*96*4).slice()
}
function hasColor(pixels,rgb){
  for(let i=0;i<pixels.length;i+=4)
    if((pixels[i]<<16|pixels[i+1]<<8|pixels[i+2])===rgb)return true
  return false
}
let clock=0
function click(x,y){
  for(const kind of [0,1,2])ui.pointerInput(kind,x,y,0,0,0,0,++clock)
}
paint()
const first=node('#left'),second=node('#right')
assert.ok(first && second && first!==second)
assert.equal(ui.textInputFlags(first),4,'read-only PTY accepts committed IME text only via host')
left.terminal.write('αβ\r\nprompt')
right.terminal.write('other')
left.render(host,false)
right.render(host,false)
paint()
click(11,14)
assert.equal(ui.focusedNode(),first)
left.render(host,true)
const focused=paint()
assert.equal(ui.nextFrameDelay(),-1,'the terminal paints its own cursor')
ui.setFrameTime(0.625,false)
assert.deepEqual(paint(),focused,'a host clock tick leaves the viewport unchanged')
assert.equal(ui.nextFrameDelay(),-1)
assert.ok(ui.setSelectionRange(first,4,0))
assert.equal(selection(),'αβ')
left.terminal.write('\r\n\x1b[41mTEST\x1b[m')
for(const [width,red] of [[400,0xc8323f],[480,0xef6f7c]]){
  const palette=Array(16).fill(0)
  palette[1]=red
  left.terminal.setPalette(palette)
  left.render(host,true)
  assert.ok(hasColor(paint(width),red),'ANSI background repainted')
  assert.equal(selection(),'αβ')
  assert.equal(field(second).trim(),'other')
  const before=field(first)
  ui.pasteText(...copy('ignored'))
  assert.equal(field(first),before)
  const count=uploads
  left.render(host,true)
  assert.equal(uploads,count)
}
click(301,14)
assert.equal(ui.focusedNode(),second)
left.terminal.write('\r\n'+Array.from({length:96},(_,i)=>'line '+i).join('\r\n'))
assert.equal(left.terminal.find('Αβ',0),1)
left.render(host,false)
assert.ok(field(first).startsWith('αβ'))
assert.ok(hasColor(paint(480),0xffad58),'search reveals a painted hit across scrollback')
assert.equal(ui.focusedNode(),second)
assert.equal(field(second).trim(),'other')
ui.focusNode(first)
left.terminal.reset()
left.terminal.write('log\r\nlog\r\nlog\r\nlog')
left.render(host,true)
assert.ok(ui.setSelectionRange(first,11,8))
left.terminal.write('\r\nlog')
left.render(host,true)
assert.deepEqual(Array.from(new Uint32Array(ui.memory.buffer,ui.fieldInfo(first),4)).slice(2),[7,4])
assert.equal(selection(),'log')
left.terminal.write('\r\nlog\r\nlog')
left.render(host,true)
assert.equal(selection(),'')
left.terminal.reset()
left.terminal.write('éabcdefghijklmnopqrstuvwxyz')
left.render(host,false)
assert.ok(ui.setSelectionRange(first,4,17))
left.terminal.resize(12,4)
left.render(host,false)
assert.equal(selection().replaceAll('\n',''),'cdefghijklmno')
// OSC 8 is metadata. Match a real text hit after a multibyte prefix
// without launching the URL or injecting a markup node.
left.terminal.reset()
left.terminal.write('é\x1b]8;;https://example.org/docs\x07<docs>\x1b]8;;\x07')
left.render(host,false)
paint(480)
const {links}=left.terminal.viewport(false)
assert.equal(links[0].url,'https://example.org/docs')
const hit=ui.textByteAt(first,26,15)
assert.ok(hit>=links[0].start && hit<links[0].end)
assert.ok(ui.setSelectionRange(first,links[0].start,links[0].end))
assert.equal(selection(),'<docs>')
assert.equal(node('docs'),0)
console.log('Terminal Wasm panes, IME routing, selection, theme, resize and search passed')
