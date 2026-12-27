// Run the optimized Spark guest with the same input snapshots as the browser.
// Read the scoreboard signals and the submitted draw records, just as a host does.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from '../package/src/browser/hop/compiler.js'
import { launch } from '../package/src/browser/hop/guest.js'

const sources = (directory, names) => Object.fromEntries(names.map(name =>
  [name, readFileSync(new URL(directory + name, import.meta.url), 'utf8')]))
const sdk = sources('../package/src/sdks/hop/', ['index.ts', 'thunder.ts', 'thumper.ts'])
const source = sources('./spark-rally-club/', ['main.ts', 'artwork.ts'])
const module = await WebAssembly.compile(await compile(source, sdk, undefined, { optimize: true }))

const left = 1, right = 2, up = 4, down = 8, space = 16, w = 32, s = 128, reset = 32768
const aspect = 1000 / 600

function match() {
  const guest = launch(module)
  const ui = {}
  function call(name, args) {
    const commands = guest(name, args)
    for (const command of commands) if (command.kind === 'signal') ui[command.name] = command.value
    return commands.find(c => c.kind === 'frame')?.value
  }
  function frame({ dt = 1/45, keys = 0, x = 0, y = 0, drag = false, ratio = aspect } = {}) {
    const frame = call('frame', [dt, ratio, 0, 0, +drag, x, y, keys])
    const d = frame.draws, view = {}
    const scaleX = Math.max(500, 300 * ratio), scaleY = scaleX / ratio
    for (let i = 0; i < d.length; i += 48) {
      const x = 500 + scaleX * d[i+12], y = 300 - scaleY * d[i+13]
      const width = Math.hypot(d[i] * scaleX, d[i+1] * scaleY)
      if (d[i+39] === 28 && d[i+43] === 112 && d[i+31] === 1) view[x < 500 ? 'red' : 'blue'] = y
      if (d[i+39] === 64 && Math.abs(width - 29) < .01) view.ball = { x, y }
    }
    return { ...frame, ...view }
  }
  call('start')
  return { ui, call, frame }
}

const controls = match()
const { call, frame, ui } = controls
assert.equal(ui.action, 'Serve')
assert.equal(ui.solo, 1)
assert.ok(frame().updates.length > 0)
assert.equal(frame().updates.length, 0, 'Textures should be retained across frames')
for (const ratio of [.48, 1, 3.3]) assert.ok(frame({ ratio }).draws.every(Number.isFinite))
for (const level of ['Pro', 'Easy', 'Club']) {
  call('difficulty')
  assert.ok(ui.level.endsWith(level))
}
call('twoPlayers')
assert.equal(ui.duo, 1)
const first = frame({ dt: 10, keys: w | down })
assert.equal(ui.action, 'Pause')
assert.ok(first.red < 300 && first.blue > 334)
assert.ok(first.ball.x > 500 && first.ball.x < 545, 'A long stall must not skip a shot')
const second = frame({ keys: left | down })
assert.ok(second.red < first.red && second.blue > first.blue)
const third = frame({ keys: s | up })
assert.ok(third.red > second.red && third.blue < second.blue)
assert.ok(frame({ keys: right | up }).red > third.red)
const paused = frame({ keys: space })
assert.equal(ui.action, 'Resume')
assert.deepEqual(frame({ keys: space | up }).draws, paused.draws)
assert.deepEqual(frame().draws, paused.draws)
frame({ keys: space })
assert.equal(ui.action, 'Pause')
frame({ keys: reset })
assert.equal(ui.action, 'Serve')
call('onePlayer')
assert.equal(ui.solo, 1)
assert.ok(frame({ drag: true, y: .8, ratio: .65 }).red < 317)
assert.ok(frame({ keys: down, dt: .06 }).red > 317)

// Read the opening shot and put the blue paddle above or below its intercept.
// Identical serves should rebound in opposite directions at opposite ends.
function returnShot(offset) {
  const { call, frame } = match()
  call('twoPlayers')
  const serve = frame({ keys: space }).ball
  const intercept = 317 + (850 - 500) * (serve.y - 317) / (serve.x - 500)
  const aim = { x: .6, y: 1 - (intercept + offset)/300, drag: true }
  let previous = serve
  for (let i = 0; i < 60; ++i) {
    const { ball } = frame(aim)
    assert.ok(ball, 'Paddle missed the predicted intercept')
    if (ball.x < previous.x) {
      const after = frame(aim).ball
      assert.ok(after.x < ball.x)
      return after.y - ball.y
    }
    previous = ball
  }
  assert.fail('Shot never reached the blue paddle')
}
assert.ok(returnShot(33) < -3)
assert.ok(returnShot(-33) > 3)

// Exercise both sides of the scoring logic and the restart path.
function play(duo, follow) {
  const { call, frame, ui } = match()
  if (duo) call('twoPlayers')
  call('toggle')
  let target = 317, points = 0, moved = false
  for (let i = 0; i < 7000 && ui.action !== 'Replay'; i++) {
    const prior = ui.hint
    const { blue, ball } = frame({ drag: follow, x: -.5, y: 1 - target/300 })
    if (ball) target = ball.y
    if (Math.abs(blue - 317) > 30) moved = true
    if (prior !== ui.hint && ui.hint.includes('+1')) points++
  }
  assert.equal(ui.action, 'Replay')
  assert.ok(points >= 4 && points <= 8)
  assert.equal(moved, !duo)
  if (follow) assert.match(ui.hint, /^(P1 wins|You win)\s+5/)
  else assert.match(ui.hint, /^CPU wins.*5$/)
  assert.ok(frame({ keys: space }).ball)
  assert.equal(ui.action, 'Pause')
}
play(false, false)
play(false, true)
play(true, true)
console.log('Rally Club retained graphics, keyboard and pointer controls, pause, rebound angles, CPU, two players and replay passed')
