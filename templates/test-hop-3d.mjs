// Exercise both interactive 3D templates through the actual Wasm guest.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from '../package/src/browser/hop/compiler.js'
import { launch } from '../package/src/browser/hop/guest.js'

const read = path => readFileSync(new URL(path, import.meta.url), 'utf8')
const sdk = Object.fromEntries(['index.ts', 'thumper.ts', 'thunder.ts'].map(name =>
  [name, read('../package/src/sdks/hop/' + name)]))

async function run(name) {
  const source = Object.fromEntries(['main.ts','artwork.ts'].map(file => [file, read('./spark-wgpu-' + name + '/' + file)]))
  const module = await WebAssembly.compile(await compile(source,sdk,undefined,{optimize:true}))
  const invoke = launch(module)
  invoke('start')
  return invoke
}

const sky = await run('babylon')
let score = 0, won = false
function ticks(n, keys) {
  for(let i=0; i<n; i++) {
    for(const cmd of sky('frame',[.05,1.6,0,0,0,0,0,keys])) {
      if (cmd.name==='score') score = cmd.value
      if (cmd.name==='goal' && cmd.value.includes('Well fed')) won = true
    }
  }
}
function hops(count, dir) {
  for (let i=0; i<count; i++) {
    ticks(16,dir | 16)
    ticks(4,0)
  }
}
ticks(3,1)
assert.equal(score,0)
sky('reset')
hops(6,1)
assert.equal(score,6)
hops(12,2)
assert.equal(score,12)
assert.equal(won,false)
hops(6,1)
assert.equal(won,true)
ticks(105,0)
assert.equal(score,0)
console.log('Sky Hop keyboard path, all 12 carrots, spring and countdown reset passed')

const playground = await run('threejs')
const frame = (pressed=0, x=0, y=0) => playground('frame',[.016,1.6,0,0,pressed,x,y,0]).find(c => c.kind==='frame').value
const initial = frame()
const cubes = draws => {
  const out = []
  for(let i=0;i<draws.length;i+=48) if(draws[i+45]) out.push(draws.subarray(i,i+48))
  return out
}
const blocks = cubes(initial.draws)
assert.equal(blocks.length,12)
// Project a cube center to drive pointer picking without screen assumptions.
const m = blocks[0], x=m[12]/m[15], y=m[13]/m[15]
const selected = cubes(frame(1,x,y).draws)
const index = selected.findIndex(d => d[40]===1 && d[41]===1 && d[42]===1)
assert.ok(index>=0)
const moved = cubes(frame(1,x+.2,y+.1).draws)[index]
assert.ok(moved[12]/moved[15] > selected[index][12]/selected[index][15]+.1)
assert.ok(frame().updates.length===0)
for (let i=0;i<240;i++) frame()
assert.equal(cubes(frame().draws).length,18)
playground('reset')
assert.equal(cubes(frame().draws).length,12)
console.log('Physics Playground instanced picking, dragging, spawning, recycling and reset passed')
