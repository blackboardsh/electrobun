// Run the same optimized Wasm and Thunder input snapshots as the game.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from '../package/src/browser/hop/compiler.js'
import { launch } from '../package/src/browser/hop/guest.js'

const files = (root, names) => Object.fromEntries(names.map(name =>
  [name, readFileSync(new URL(root+name, import.meta.url), 'utf8')]))
const sources = files('./spark-moonfall/', ['main.ts','artwork.ts'])
const sdk = files('../package/src/sdks/hop/', ['index.ts','thunder.ts','thumper.ts'])
async function build(main) {
  const binary = await compile({...sources, 'main.ts': main}, sdk, undefined, {optimize:true})
  // No desktop snapshot. The strict browser guest rejects unsupported imports.
  const guest = launch(await WebAssembly.compile(binary))
  const start = guest('start')
  assert.deepEqual(start.find(c=>c.kind==='size').value,[1040,648])
  return guest
}
let invoke = await build(sources['main.ts'])

const left=1, right=2, up=4, down=8, space=16
const state = {}
let scene

function send(name, args) {
  for (const cmd of invoke(name,args)) {
    if (cmd.kind === 'signal') state[cmd.name] = cmd.value
    if (cmd.kind === 'frame') scene = cmd.value
  }
}

function tick(keys=0, press=0, x=0, y=0, dt=.05, w=1040, h=590, reducedMotion=0) {
  send('frame',[dt,w/h,0,0,press,x,y,keys,w,h,reducedMotion])
}
function fly(n, keys=0, press=0, x=0, y=0) {
  for (let i=0;i<n;i++) tick(keys,press,x,y)
}
function reset() {
  tick(down)
  tick()
}

// Observe the cockpit by reading the submitted transforms. Resizing the
// view cannot affect the physics. The artwork is uploaded just once.
tick()
// On the launch screen the ship and deck are upright. Find each mesh
// from its projected dimensions, without depending on upload order.
function cockpit() {
  const draws = []
  for (let i=0;i<scene.draws.length;i+=48) draws.push(scene.draws.subarray(i,i+48))
  const mesh = predicate => {
    const matches = draws.filter(d=>d[1]===0 && predicate(d[0]*520,-d[5]*295))
    assert.equal(matches.length,1)
    return matches[0][44]
  }
  const ship = mesh((w,h)=>Math.abs(w/h-90/86)<.001)
  const pad = mesh((w,h)=>Math.abs(w/h-176/22)<.01 && w>100)
  const flame = mesh(w=>Math.abs(w-draw(ship)[0]*520*24/90)<.001)
  return {ship,pad,flame}
}
const {ship,pad,flame}=cockpit()
assert.deepEqual(scene.updates.filter(a=>a.pixels).map(a=>[a.width,a.height]).sort(),[[1,64],[65,65]],
  'only the line brush and soft glow require textures')
function draw(id) {
  for (let i=0;i<scene.draws.length;i+=48)
    if (scene.draws[i+44]===id) return scene.draws.subarray(i,i+48)
}
const spawn=draw(ship), originalPad=draw(pad)
fly(10)
assert.deepEqual(draw(ship),spawn)
assert.equal(scene.updates.length,0)
tick(0,0,0,0,.05,360,540)
assert.ok(draw(ship)[13] > draw(pad)[13])
tick()
assert.deepEqual(draw(ship),spawn)
send('action')
assert.equal(state.button,'Reset')
fly(40)
const coasting=draw(ship)
assert.ok(coasting[13] < spawn[13] && !draw(flame))
send('action')
assert.equal(state.button,'Launch')
tick()
assert.deepEqual(draw(ship),spawn)

// One long frame is bounded. Dragging fires and steers, and letting go
// releases the throttle and brings the cabin back upright.
tick(space,0,0,0,12)
const stalled=draw(ship)
reset()
tick(space,0,0,0,.08)
assert.deepEqual(draw(ship),stalled)
reset()
tick(0,1)
fly(6,0,1,.5)
assert.ok(draw(flame) && draw(ship)[1]<0)
fly(7)
assert.ok(!draw(flame) && draw(ship)[1]===0)
fly(6,0,1,-.32,-.85)
assert.ok(draw(flame) && draw(ship)[1]>0)
reset()
fly(16,space)
assert.match(state.status,/Climbing/)
fly(164,space)
assert.match(state.status,/Out of fuel/)
assert.ok(draw(ship) && !draw(flame),'an empty tank cuts off thrust')

// A phone player following only the cockpit cues should be able to land.
// Allow 200 ms between seeing an instruction and responding to it.
reset()
send('action')
const touches = Array(12).fill(0)
let sawBrake=false, sawRelease=false
for (let i=0;i<720 && state.button==='Reset';i++) {
  tick(0,touches.shift(),0,0,1/60,360,540)
  const brake=state.status.startsWith('Hold thrust to ')
  if (brake) sawBrake=true
  if (state.status.startsWith('Release thrust')) sawRelease=true
  touches.push(brake ? 1 : 0)
}
assert.ok(sawBrake && sawRelease)
assert.match(state.status,/Pad 01 secured/)

// Timing alone cannot pass the other checks.
reset()
tick(space)
fly(138)
assert.equal(state.button,'Retry')
assert.ok(!draw(ship))
const sparks=scene.draws.length
tick(0,0,0,0,0,1040,590,1)
assert.ok(sparks > scene.draws.length+48*30,'reduced motion suppresses the impact burst')
fly(12)
assert.match(state.status,/thrust sooner/)
reset()
fly(15,left)
fly(150)
assert.match(state.status,/Both feet/)
reset()
fly(130,right)
assert.match(state.status,/landing zone/)

function approach(key=space) {
  tick(key)
  fly(101)
  assert.match(state.status,/Hold thrust/)
  fly(60,key)
  assert.ok(draw(pad)[0] > originalPad[0]*1.2, 'zoom in for final approach')
  tick(0,0,0,0,0,1040,590,1)
  assert.equal(draw(pad)[0],originalPad[0], 'steady camera with reduced motion')
  fly(24)
}
for (const [key, reason] of [[left,/level out/],[right,/drift/]]) {
  reset()
  approach()
  fly(12,key)
  assert.equal(state.warning,1)
  assert.match(state.status,reason)
}

// Three flights. Coast after the first tap, trim horizontal speed,
// then fire the engine and release it just before contact.
reset()
approach()
fly(25)
assert.match(state.status,/Pad 01 secured/)
assert.equal(state.button,'Next site')
const points = () => Number(state.status.match(/(\d+) pts/)[1])
const first=points()
assert.ok(first>100 && first<1000)
reset()
approach()
fly(25)
assert.equal(points(),first,'repeating a touchdown does not double the score')
send('action')
tick(0,1)
tick()
fly(8,0,1,-.32,-.85)
fly(74)
fly(12,0,1,.32,-.85)
fly(6)
fly(60,0,1)
fly(54)
assert.match(state.status,/Pad 02 secured/)
const second=points()
assert.ok(second>first && second<=first+1000)
tick(space)
tick()
tick(up)
fly(25,right)
fly(52)
fly(18,left)
fly(6)
fly(60,up)
fly(50)
assert.equal(state.safe,1)
assert.equal(state.button,'Replay')
assert.match(state.status,/All three sites/)
assert.ok(points()>second && points()<=second+1000)
send('action')
tick()
assert.deepEqual(draw(ship),spawn)

approach()
fly(25)
assert.equal(points(),first,'replaying clears the previous mission score')

// Recompile the two edits described in the README. Measure the pad shift
// in units of the original 44 m deck, then coast for the same two seconds.
invoke = await build(sources['main.ts']
  .replace('padX: 10', 'padX: -24')
  .replace('GRAVITY: f32 = 2.4', 'GRAVITY: f32 = 1.2'))
tick()
const {pad:remixedPad, ship:remixedShip}=cockpit()
const movedPad=draw(remixedPad)
assert.ok(Math.abs((originalPad[12]-movedPad[12])/originalPad[0]-34/44) < .001)
assert.deepEqual(draw(remixedShip),spawn)
send('action')
fly(40)
assert.equal(draw(remixedShip)[12],coasting[12])
assert.ok(draw(remixedShip)[13] > coasting[13]+.025,'half gravity slows the fall')
console.log('Moonfall passed vectors, controls, fuel, impacts, reduced motion, scoring, replay and live edits')
