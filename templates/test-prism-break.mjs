// Exercise the optimized game through ordinary controls and rendered output.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from '../package/src/browser/hop/compiler.js'
import { launch } from '../package/src/browser/hop/guest.js'

const files = (dir, names) => Object.fromEntries(names.map(name =>
  [name, readFileSync(new URL(dir + name, import.meta.url), 'utf8')]))
const sdk = files('../package/src/sdks/hop/', ['index.ts', 'thunder.ts'])
const game = files('./spark-prism-break/', ['main.ts', 'artwork.ts'])

async function build(native) {
  const bytes = await compile(game, sdk, undefined, { optimize: true, native })
  return launch(await WebAssembly.compile(bytes))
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
const tick = (keys = 0, mouse = 0, down = 0, dt = 1 / 30, aspect = 900 / 550) =>
  send('frame', [dt, aspect, 0, 0, down, mouse, 0, keys, 900, 900 / aspect])

// Each sprite has a distinct texture width. The last orb is the ball
// above its fading trail. Read the projected positions in clip space.
function inspect({ draws }) {
  const view = { bricks: 0 }
  for (let i = 0; i < draws.length; i += 48) {
    const x = draws[i + 12], y = draws[i + 13], width = draws[i + 39]
    if (width === 72) view.ball = { x, y }
    if (width === 384) view.pad = x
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
assert.ok(inspect(tick(SPACE)).ball.y > ready.ball.y)
let view = inspect(tick(SPACE))
assert.equal(ui.button, 'Pause')
for (let i = 0; i < 22; i++) view = inspect(tick())
assert.equal(ready.bricks - view.bricks, 8)
assert.equal(ui.points, '003600')
assert.equal(ui.message, '8 in a row')

const paused = inspect(tick(SPACE))
assert.equal(ui.button, 'Resume')
assert.deepEqual(inspect(tick(LEFT, .9, 0, 1)), paused)
send('action')
assert.equal(ui.button, 'Pause')
assert.notDeepEqual(inspect(tick()), paused)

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
  assert.equal(left.bricks, ready.bricks)
  assert.ok(left.ball.y > -1 && left.ball.y < 0)
  for (let i = 0; i < 12; i++) view = inspect(tick(0, 1, 1, 1 / 30, aspect))
  assert.ok(view.pad > 0)
  assert.equal(ui.playing, 1)
}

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
  send('action')
}
assert.equal(ui.points, '000000')
assert.equal(ui.button, 'Launch')
assert.equal(ui.stage, '01 / 05')

// The desktop guest builds its landscape in slices. Its final retained
// textures must match the browser's single-pass artwork byte for byte.
const desktop = await build(true)
desktop('start')
let nativeFrame
for (let i = 0; i < 32; i++) {
  nativeFrame = desktop('frame', [1 / 30, 900 / 550, 0, 0, 0]).find(c => c.kind === 'frame').value
  if (inspect(nativeFrame).bricks) break
}
assert.deepEqual(inspect(nativeFrame), ready)
const textures = frame => frame.updates.filter(u => u.pixels).map(u => u.pixels)
assert.deepEqual(textures(nativeFrame), textures(first))
console.log('Prism Break controls, resizes, chain, replay, five stages and desktop textures passed')
