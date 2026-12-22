// Build a self-terminating guest for a local macOS runner fixture.
import {compile} from '../../../browser/hop/compiler.js'
import {launch} from '../../../browser/hop/guest.js'
import {readFileSync,writeFileSync} from 'node:fs'
import assert from 'node:assert/strict'
const read = name => readFileSync(new URL(name,import.meta.url),'utf8')
const sdk = Object.fromEntries(['index.ts','thunder.ts'].map(k=>[k,read('../../../sdks/hop/'+k)]))
const src = read('../../../../../templates/spark-bvh/main.ts')
const shader = read('../../../../../templates/spark-bvh/shaders.ts')
const guest=launch(await WebAssembly.compile(await compile({'main.ts':src,'shaders.ts':shader},sdk)))
assert.match(guest('start').find(c=>c.name==='status').value,/Requires a Thunder/)
assert.equal(guest('frame',[.016,1,0,0,0])[0].kind,'frame')
const test = src.replace('export function frame','function step')+`
import { quit } from "electrobun"
let frames:i32=0
export function frame(dt:f32,aspect:f32,dx:f32,dy:f32,pressed:i32):void {
  step(dt,aspect,dx,dy,pressed)
  if (++frames==8) {
    assert((scene!==null)==${process.argv.includes('--hardware')})
    assert(scene!==null || batch!==null)
    if(scene) scene!.dispose()
    if(batch) batch!.dispose()
    quit()
  }
}`
writeFileSync(process.argv[2],await compile({'main.ts':test,'shaders.ts':shader},sdk,()=>null,{native:true,optimize:true}))
