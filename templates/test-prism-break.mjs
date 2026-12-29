// Exercise the optimized game through ordinary controls and rendered output.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from '../package/src/browser/hop/compiler.js'
import { launch } from '../package/src/browser/hop/guest.js'
import { indexedCPU } from '../package/src/browser/hop/indexed-renderer.js'

const files = (dir, names) => Object.fromEntries(names.map(name =>
  [name, readFileSync(new URL(dir + name, import.meta.url), 'utf8')]))
const sdk = files('../package/src/sdks/hop/', ['index.ts', 'thunder.ts'])
const game = files('./spark-prism-break/', ['main.ts', 'artwork.ts'])

async function build(native, main = game['main.ts']) {
  const source = { ...game, 'main.ts': main }
  const bytes = await compile(source, sdk, undefined, { optimize: true, native })
  const module = await WebAssembly.compile(bytes)
  // Run with strict Remix imports, without a desktop snapshot or bindings.
  if (!native) {
    const imports = WebAssembly.Module.imports(module).map(i => i.module + '.' + i.name)
    assert.deepEqual(imports.sort(), [
      'env.abort', 'hop.indexed', 'hop.input', 'hop.resource',
      'hop.signal', 'hop.size', 'hop.text', 'hop.window',
    ])
  }
  return launch(module)
}

const invoke = await build(false)
const ui = {}
function send(name, args) {
  let frame
  for (const command of invoke(name, args)) {
    if (command.kind === 'signal') ui[command.name] = command.value
    if (command.kind === 'frame') frame = command.value
  }
  return frame
}

const LEFT = 1, RIGHT = 2, SPACE = 16
const tick = (keys = 0, mouse = 0, down = 0, dt = 1 / 30, aspect = 900 / 550, reduced = 0) =>
  send('frame', [dt, aspect, 0, 0, down, mouse, 0, keys, 900, 900 / aspect, reduced])

// The paddle, bricks and orb have distinct widths. The last orb is the ball
// above its fading trail. Read the projected positions in clip space.
function inspect({ draws }) {
  const view = { bricks: 0 }
  for (let i = 0; i < draws.length; i += 48) {
    const x = draws[i + 12], y = draws[i + 13], width = draws[i + 39]
    if (width === 72) view.ball = { x, y }
    if (width === 384) {
      view.pad = x
      view.padWidth = draws[i]
    }
    if (width === 160) view.bricks++
  }
  return view
}

send('start')
assert.equal(ui.button, 'Launch')
assert.equal(ui.points, '000000')
assert.equal(ui.livesLabel, '3 lives')
const first = tick()
const ready = inspect(first)
assert.ok(ready.bricks > 50)
assert.equal(ready.pad, 0)
assert.equal(tick().updates.length, 0)
assert.ok(inspect(tick(LEFT)).pad < 0)
assert.equal(inspect(tick(RIGHT)).pad, 0)
const serve = inspect(tick(SPACE))
assert.ok(serve.ball.y > ready.ball.y)
let view = inspect(tick(SPACE))
assert.equal(ui.button, 'Pause')
for (let i = 0; i < 22; i++) view = inspect(tick())
assert.equal(ready.bricks - view.bricks, 8)
assert.equal(ui.points, '003600')
assert.equal(ui.best, '003600')
assert.equal(ui.message, '8 in a row')

const paused = inspect(tick(SPACE))
assert.equal(ui.button, 'Resume')
assert.deepEqual(inspect(tick(LEFT, .9, 0, 1)), paused)
send('action')
assert.equal(ui.button, 'Pause')
assert.notDeepEqual(inspect(tick()), paused)

// A reduced-motion rally follows the same path without the moving shards.
const burst = reduced => {
  send('reset')
  send('action')
  let scene
  for (let i = 0; i < 22; i++) scene = tick(0, 0, 0, 1/30, 900/550, reduced)
  return scene
}
const lively = burst(0), still = burst(1)
assert.deepEqual(inspect(lively), inspect(still))
assert.ok(lively.draws.length > still.draws.length + 48*50)
assert.ok(lively.draws.length < 48*512)


// A suspended window can report a large elapsed time. Cap the catch-up,
// preserve the ball during a resize, and keep pointer control at both rails.
send('reset')
send('action')
const long = inspect(tick(0, 0, 0, 5))
send('reset')
send('action')
assert.deepEqual(inspect(tick(0, 0, 0, .075)), long)
for (const aspect of [.64, 2.8, 900 / 550]) {
  send('reset')
  tick(0, 0, 0, 0, aspect)
  const left = inspect(tick(0, -1, 1, 0, aspect))
  assert.ok(left.pad < 0)
  assert.equal(left.pad, left.ball.x)
  assert.ok(inspect(tick(0, -1, 1, 1 / 30, aspect)).ball.x > left.pad)
  assert.equal(left.bricks, ready.bricks)
  assert.ok(left.ball.y > -1 && left.ball.y < 0)
  for (let i = 0; i < 12; i++) view = inspect(tick(0, 1, 1, 1 / 30, aspect))
  assert.ok(view.pad > 0)
  assert.equal(ui.playing, 1)
}

send('reset')
assert.equal(ui.best, '003600')
tick() // Release the drag from the aspect-ratio checks.
const right = inspect(tick(0, 1, 1, 0))
assert.ok(inspect(tick(0, 1, 1)).ball.x < right.pad)
send('reset')
for (let life = 3; life > 0; life--) {
  tick() // Release the pointer before the next serve.
  const launch = inspect(tick(0, 0, 1))
  assert.equal(ui.button, 'Pause')
  assert.ok(launch.ball.y > ready.ball.y)
  for (let i = 0; i < 260 && ui.playing; i++) tick(0, life === 2 ? .94 : -.94)
  assert.equal(ui.livesLabel, (life - 1) + (life === 2 ? ' life' : ' lives'))
}
assert.equal(ui.message, 'Game over')
send('action')
assert.equal(ui.button, 'Launch')
assert.deepEqual(inspect(tick()), ready)

// Steer from the projected ball alone. Vary the contact point on each
// return to avoid repeated vertical volleys. Complete all stages in order.
let finalScore
for (let level = 1; level <= 5; level++) {
  assert.equal(ui.stage, '0' + level + ' / 05')
  send('action')
  let cursor = 0
  for (let n = 0; n < 7000 && ui.playing; n++) {
    const { ball } = inspect(tick(0, cursor))
    if (ball) cursor = ball.x + .061 * Math.sin(n / 13)
  }
  assert.equal(ui.message, level < 5 ? 'Stage clear!' : 'All stages clear!')
  assert.equal(inspect(tick()).bricks, 0)
  finalScore = ui.points
  send('action')
}
assert.equal(ui.best, finalScore)
assert.equal(ui.points, '000000')
assert.equal(ui.button, 'Launch')
assert.equal(ui.stage, '01 / 05')

// Compile the README edits in memory, observing the same public controls.
const edit = await build(false, game['main.ts']
  .replace('"......p......"', '"*************"')
  .replace('PADDLE_WIDTH: f32 = 156', 'PADDLE_WIDTH: f32 = 312')
  .replace('LAUNCH_SPEED: f32 = 448', 'LAUNCH_SPEED: f32 = 224'))
const render = guest => guest('frame', [1 / 30, 900 / 550, 0, 0, 0, 0, 0, 0, 900, 550])
  .find(c => c.kind === 'frame').value
const frame = guest => inspect(render(guest))
edit('start')
const edited = render(edit)
const gold = inspect(edited)
assert.equal(gold.bricks, ready.bricks + 12)
assert.equal(gold.padWidth, ready.padWidth * 2)
edit('action')
assert.ok(Math.abs(frame(edit).ball.x * 2 - serve.ball.x) < 1e-5)
for (let i = 1; i < 56; i++) view = frame(edit)
assert.equal(gold.bricks - view.bricks, 30)

// Dash checks the edited row from the actual colors in each 44x10 center.
// The white etching must leave the pink beacon and gold stars visible.
function checkRow(scene, edited) {
  const pixels = new Uint8ClampedArray(900*550*4)
  const renderer = indexedCPU({
    createImageData: () => ({data: pixels}), putImageData() {}
  }, {width: 900, height: 550})
  renderer.draw(scene)
  renderer.dispose()
  for (let col = -6; col <= 6; col++) {
    let gold = 0, pink = 0
    for (let y = 269; y < 279; y++) for (let dx = -22; dx < 22; dx++) {
      const pos = (y*900 + 450 + col*65 + dx)*4
      const r = pixels[pos], g = pixels[pos+1], b = pixels[pos+2]
      if (r > 185 && g > 110 && g > b+38) gold++
      if (r > 180 && b > 145 && g < b-30) pink++
    }
    assert.equal(gold > 88, edited)
    assert.equal(pink > 88, !edited && col === 0)
  }
}
checkRow(first, false)
checkRow(edited, true)

// A blank map must be winnable. Clear two plain bricks with a charged
// shot off the ceiling, then check bounds on a map of mixed-length rows.
const rough = await build(false, game['main.ts'].replace('  firstLevel,',
  '  [], ["", "", "..........rr."], ["r", "g?c", "bbbbbbbbbbbbbbbb", "", "", "", "", "", "o"], firstLevel,'))
rough('start')
assert.equal(frame(rough).bricks, 7)
rough('action')
for (let i = 0; i < 50; i++) view = frame(rough)
assert.equal(view.bricks, 0)
rough('action')
assert.equal(frame(rough).bricks, 2)
rough('action')
for (let i = 0; i < 50; i++) view = frame(rough)
assert.equal(view.bricks, 0)
rough('action')
assert.equal(frame(rough).bricks, 1 + 2 + 13)

// Both guests present the same vector artwork on the very first frame.
const desktop = await build(true)
desktop('start')
const nativeFrame = render(desktop)
assert.deepEqual(inspect(nativeFrame), ready)
const textures = frame => frame.updates.filter(u => u.pixels).map(u => u.pixels)
assert.deepEqual(textures(nativeFrame), textures(first))
assert.ok(textures(first).reduce((n, t) => n + t.byteLength, 0) < 2*1024*1024)
console.log('Prism Break controls, effects, five stages, Remix pixels, map bounds and desktop textures passed')
