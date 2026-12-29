// Exercise both interactive Thunder templates through the actual Wasm guest.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from '../package/src/browser/hop/compiler.js'
import { launch } from '../package/src/browser/hop/guest.js'

const read = path => readFileSync(new URL(path, import.meta.url), 'utf8')
const sdk = Object.fromEntries(['index.ts', 'thumper.ts', 'thunder.ts'].map(name =>
  [name, read('../package/src/sdks/hop/' + name)]))

async function run(name, observe = '', edit = source => source) {
  const source = Object.fromEntries(['main.ts','artwork.ts'].map(file => [file, read('./spark-wgpu-' + name + '/' + file)]))
  source['main.ts'] = edit(source['main.ts']) + observe
  const module = await WebAssembly.compile(await compile(source,sdk,undefined,{optimize:true}))
  const invoke = launch(module)
  invoke('start')
  return invoke
}

// Observe the actual game state from the test module. All gameplay transitions
// below use the public buttons or the real Thunder key bits.
const probe = `
  import { signal } from "electrobun"
  export function inspect():void {
    signal("x",x)
    signal("y",y)
    signal("coins",coins)
    signal("lives",hearts)
    signal("checkpoint",checkpoint?1:0)
    signal("won",won?1:0)
    signal("firstBrick",bricks[0].kind)
    signal("gift",bricks[1].kind)
    signal("stomped",bugs[0].flat>0?1:0)
  }
  export function inspectMap():void {
    signal("gifts",total-rings.length)
    signal("blocks",bricks.length)
    signal("thirdX",bricks[2].x)
    signal("secondX",bricks[1].x)
  }
  export function inspectArt():void {
    signal("brick",tiles[0].handle())
    signal("bunny",buns[0].handle())
    signal("ground",islands[0].rock.handle())
    signal("heart",heartsArt[1].handle())
    signal("title",title.handle())
  }
  export function collectExtra():void { coins=105 }
`
const sky = await run('babylon', probe)
const state = () => Object.fromEntries(sky('inspect').map(c => [c.name,c.value]))
const tick = (keys=0,down=0,px=0) => {
  const frame = sky('frame',[1/60,1.98,0,0,down,px,0,keys]).find(c => c.kind === 'frame')
  assert.ok(frame.value.draws.length > 0 && frame.value.draws.length < 128*48)
  return frame.value
}
function ticks(count,keys=0) {
  for (let i=0; i<count; i++) tick(keys)
  return state()
}
const start = state()
assert.ok(tick().updates.length > 10)
assert.equal(tick().updates.length,0,'idle frame reuses art')
tick(16)
const short = ticks(15).y
sky('reset')
const heldY = ticks(16,16).y
assert.ok(heldY < short-10,'press duration controls jump height')
sky('reset')
for(let i=0; i<20; i++) tick(0,1,.7)
assert.ok(state().x > start.x + 20 && state().y < start.y - 35,'pointer jumps and steers')
sky('reset')
ticks(39,2)
ticks(12)
sky('jump')
assert.equal(ticks(15).firstBrick,-1,'break brick from below')
sky('reset')
ticks(46,2)
const approach = ticks(12)
assert.equal(approach.coins,3)
ticks(15,16)
assert.equal(state().gift,2)
assert.equal(state().coins,4)
ticks(32)
assert.equal(ticks(15,16).coins,4,'spent block does not award twice')
sky('reset')
ticks(51,2)
ticks(32,18)
assert.equal(ticks(14,2).stomped,1)
assert.equal(state().lives,3)
sky('reset')
assert.ok(ticks(99,2).lives<3,'walking into a sprout damages the player')

// Stop on the first brick row, then clear the higher route in one jump.
sky('reset')
ticks(25,2)
ticks(28,18)
const launchSpot = ticks(18)
assert.equal(launchSpot.y,107)
ticks(32,18)
const upper = ticks(13,2)
assert.equal(upper.y,59)
assert.equal(upper.coins,launchSpot.coins+3,'collect the entire first high trail')

// A complete perfect-health line. Drop the jump at the middle flag on
// the first run, and verify the same location is safe after respawn.
const presses=[25,121,227,282,323,382,487,543,585,665,719,779,827,885,946]
function play(frames,count) {
  sky('reset')
  for(let i=0;i<frames;i++) tick(presses.some((t,j)=>j<count && i>=t && i<t+32)?18:2)
  return state()
}
const recovered = play(527,6)
assert.equal(recovered.checkpoint,1)
assert.equal(recovered.lives,2)
assert.ok(recovered.x>1000 && recovered.x<1150)
assert.equal(recovered.y,start.y)
const final = play(960,presses.length)
assert.equal(final.won,1)
assert.equal(final.lives,3)
assert.ok(final.coins>=40)
assert.equal(ticks(70).y,start.y,'win finishes the leap at the flag')
tick(32768)
assert.deepEqual(state(),start)
console.log('Sky Hop controls, bricks, single rewards, stomps, damage, checkpoint, finish and replay passed')

// Measure the rendered quads, independent of texture resolution and camera math.
const art = Object.fromEntries(sky('inspectArt').map(c => [c.name,c.value]))
for (const [w,h,columns] of [[960,484,32],[390,788,16]]) {
  const { draws } = sky('frame',[1/60,w/h,0,0,0,0,0,0,w,h,0,w*2,h*2]).find(c => c.kind==='frame').value
  function box(name) {
    for(let i=0;i<draws.length;i+=48) if(draws[i+45]===art[name]) {
      const width=Math.abs(draws[i])*w/2, height=Math.abs(draws[i+5])*h/2
      const x=((1+draws[i+12])*w-width)/2, y=((1-draws[i+13])*h-height)/2
      return { x,y,width,height }
    }
    assert.fail(`Missing ${name} at ${w}×${h}`)
  }
  const brick=box('brick'), bunny=box('bunny'), heart=box('heart')
  assert.ok(brick.width*columns <= w+.01,`Show at least ${columns} tiles at ${w}×${h}`)
  assert.ok(Math.abs(brick.width-brick.height)<.01,'tiles stay square')
  assert.ok(bunny.height<=2*brick.height,'bunny stays within two tile heights')
  assert.ok(Math.abs(bunny.y+bunny.height-box('ground').y)<1,'bunny stands on the ground')
  assert.ok(heart.width>=12,'health stays readable')
  for(const sprite of [brick,bunny,heart,box('title')]) {
    assert.ok(sprite.x>=0 && sprite.y>=0 && sprite.x+sprite.width<=w && sprite.y+sprite.height<=h,
      `Keep the starting scene in view at ${w}×${h}`)
  }
}
console.log('Sky Hop desktop and portrait framing passed')

// Recompile the two edits suggested at the top of main.ts. Exercise the
// same key input and check the actual level data used for collisions.
const lowGravity = await run('babylon', probe, source => source
  .replace('GRAVITY: f32 = 605', 'GRAVITY: f32 = 360')
  .replace('row(8,107,"#*#")','row(8,107,"** **")'))
const map = game => Object.fromEntries(game('inspectMap').map(c => [c.name, c.value]))
const original = map(sky), edited = map(lowGravity)
assert.equal(edited.gifts,original.gifts+3)
assert.equal(edited.blocks,original.blocks+1)
assert.equal(edited.thirdX-edited.secondX,32)
const editedTick = () => lowGravity('frame',[1/60,1.98,0,0,0,0,0,16]).find(c => c.kind === 'frame').value
for(let i=0;i<16;i++) editedTick()
assert.ok(lowGravity('inspect').find(c => c.name==='y').value < heldY-6)
lowGravity('collectExtra')
assert.ok(editedTick().draws.length>0,'extra coins fit in the scoreboard')
console.log('Sky Hop recompiled level, gravity and extended coin counter passed')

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
