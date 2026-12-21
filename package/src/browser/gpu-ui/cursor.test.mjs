import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {surface} from './surface.js'
import {syncCursor} from './cursor.js'

const module=new WebAssembly.Module(readFileSync(new URL('../../ui-core/zig-out/browser/ui.wasm',import.meta.url)))
const {ui,copy}=surface(module,readFileSync(new URL('./components/JetBrainsMono-Regular.ttf',import.meta.url)),()=>{},()=>{})
const css='body{margin:0}div,a,input{display:block;height:30px;width:200px;box-sizing:border-box;line-height:30px}#edge:hover{cursor:ew-resize}'
assert.ok(ui.mount(...copy('<div>Hello</div><a href="/"><span>link</span></a><input><div id="edge"></div>'),...copy(css)))
const root={style:{}}
function hover(x,y,expected){
  ui.movePointer(x,y,0,0,0,0,0)
  ui.frame(240,180,1)
  syncCursor(root,ui)
  assert.equal(root.style.cursor,expected)
}
ui.frame(240,180,1)
hover(5,14,'text')
hover(180,14,'default')
hover(5,44,'pointer')
hover(8,74,'text')
hover(18,103,'ew-resize')
ui.pointerInput(3,0,0,0,0,0,0,0)
syncCursor(root,ui)
assert.equal(root.style.cursor,'default')
console.log('GPU UI cursor keywords and browser synchronization passed')
