// Exercise both render paths with the real Spark guest. The pilot receives
// only rendered positions, just like someone playing with a pointer.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from '../package/src/browser/hop/compiler.js'
import { launch } from '../package/src/browser/hop/guest.js'

const files = (root, names) => Object.fromEntries(names.map(name =>
  [name, readFileSync(new URL(root + name, import.meta.url), 'utf8')]))
const sdk = files('../package/src/sdks/hop/', ['index.ts', 'thunder.ts'])
const source = files('./spark-drift-belt/', ['main.ts', 'artwork.ts'])
const RIGHT = 2, UP = 4, DOWN = 8, SPACE = 16
const aspect = 1.7

async function play(project, native = false) {
  const binary = await compile(project, sdk, undefined, { optimize: true, native })
  const module = await WebAssembly.compile(binary)
  // Remixes have no desktop snapshot, file access or network imports.
  const imports = new Set(['env.abort', 'hop.input', 'hop.text', 'hop.window',
    'hop.size', 'hop.resource', 'hop.indexed'])
  for (const entry of WebAssembly.Module.imports(module)) {
    const name = entry.module + '.' + entry.name
    assert.ok(imports.has(name), 'unexpected Drift Belt import ' + name)
  }
  const invoke = launch(module)
  const signals = {}
  const ore = new Set()
  let skiff, frame
  function event(name, ...args) {
    for (const cmd of invoke(name, args)) {
      if (cmd.kind === 'signal') signals[cmd.name] = cmd.value
      if (cmd.kind !== 'frame') continue
      frame = cmd.value
      assert.ok(frame.draws.length > 0 && frame.draws.length <= 1024 * 48)
      for (const { id, width, height } of frame.updates) {
        if (width === 240 && height === 200) skiff = id
        if (width === height && width === (native ? 88 : 160)) ore.add(id)
      }
    }
  }
  function tick(keys = 0, pointer = null, dt = .05, ratio = aspect) {
    event('frame', dt, ratio, 0, 0, +!!pointer, pointer?.x ?? 0, pointer?.y ?? 0,
      keys, 560 * ratio, 560)
  }
  function sprites(match) {
    const out = [], d = frame.draws
    for (let i = 0; i < d.length; i += 48) {
      if (!match(d[i + 45])) continue
      const x = d[i + 12], y = d[i + 13]
      if (Math.abs(x) > 1 || Math.abs(y) > 1) continue // seam copies
      out.push({ x, y, angle: Math.atan2(-d[i + 1], d[i] * aspect) })
    }
    return out
  }
  const ship = () => sprites(id => id === skiff)[0]
  const rocks = () => sprites(id => ore.has(id))

  event('start')
  for (let i = 0; i < 25; i++) tick()
  assert.equal(signals.action, 'Play')
  assert.equal(ore.size, 6)
  assert.equal(frame.updates.length, 0)
  return { event, tick, signals, ship, rocks, draws: () => frame.draws }
}

let defaultTravel
for (const native of [false, true]) {
  const { event, tick, signals, ship, rocks, draws } = await play(source, native)
  assert.equal(rocks().length, 6)
  const initial = ship()
  for (let i = 0; i < 4; i++) tick(RIGHT | UP)
  const flying = ship()
  assert.ok(flying.angle > initial.angle + .6 && flying.x > initial.x)
  if (!native) defaultTravel = flying.x - initial.x
  for (let i = 0; i < 6; i++) tick()
  const coast = ship()
  assert.ok(coast.x > flying.x)
  for (let i = 0; i < 6; i++) tick(DOWN)
  assert.ok(ship().x - coast.x < (coast.x - flying.x) * .65)
  event('toggle')
  tick()
  assert.equal(signals.action, 'Resume')
  const still = draws()
  tick(UP | RIGHT)
  assert.deepEqual(draws(), still)
  event('toggle')
  assert.equal(signals.action, 'Pause')

  event('reset')
  tick(UP, null, 7)
  const afterStall = ship()
  event('reset')
  tick(UP, null, .08)
  assert.deepEqual(ship(), afterStall, 'catch-up time is capped')
  event('reset')
  tick(SPACE, null, .004) // shorter than one 120 Hz step
  for (let i = 0; i < 9; i++) tick()
  assert.match(signals.status, /Hull 3\. Score 100\. Rocks remaining 7/)
  assert.equal(rocks().length, 7)

  // The opening trajectories converge on the stationary ship.
  const hits = []
  for (let i = 0; i < 650 && signals.action !== 'Replay'; i++) {
    tick()
    if (signals.status.includes('Hull ' + (2 - hits.length) + '.')) hits.push(i)
  }
  assert.equal(hits.length, 3)
  assert.ok(hits[1] - hits[0] >= 39 && hits[2] - hits[1] >= 39)
  assert.equal(signals.action, 'Replay')
  assert.equal(ship(), undefined)
  for (let i = 0; i < 12; i++) tick()
  tick(SPACE)
  assert.match(signals.status, /Wave 1\. Hull 3\. Score 0\. Rocks remaining 6/)
  assert.equal(signals.action, 'Pause')

  event('reset')
  tick()
  for (let i = 0; i < 800 && !signals.status.includes('Wave 3.'); i++) {
    const p = ship()
    assert.ok(p, 'pointer pilot lost the ship')
    const distance = r => Math.hypot((r.x - p.x) * aspect, r.y - p.y)
    const nearest = rocks().sort((a, b) => distance(a) - distance(b))[0]
    tick(0, nearest)
  }
  assert.match(signals.status, /Wave 3\. Hull 3\. Score 10850\. Rocks remaining 6/)
  const before = ship()
  for (const ratio of [.52, 1, 3, aspect]) {
    tick(0, null, 0, ratio)
    assert.ok(Math.abs(before.x - ship().x) < .0001 && Math.abs(before.y - ship().y) < .0001)
    assert.equal(rocks().length, 6)
  }
  console.log('Drift Belt', native ? 'desktop' : 'browser',
    'passed thrust, drift, brakes, pause, split, shield, replay, pointer, two waves and resize')
}

// Compile the two edits suggested in main.ts. Check the new rock on the title
// screen, then apply the same controls as the original below the speed limit.
const edited = source['main.ts']
  .replace('THRUST: f32 = 365', 'THRUST: f32 = 730')
  .replace('// openingRock(0.90, 0.68, LARGE, 55)', 'openingRock(0.90, 0.68, LARGE, 55)')
const remix = await play({ ...source, 'main.ts': edited })
const extraRock = () => remix.rocks().find(r =>
  Math.abs(r.x - .8) < .0001 && Math.abs(r.y + .36) < .0001)
assert.equal(remix.rocks().length, 7)
assert.ok(extraRock(), 'seventh rock appears at 90% across and 68% down')
const startX = remix.ship().x
for (let i = 0; i < 4; i++) remix.tick(RIGHT | UP)
const boostedTravel = remix.ship().x - startX
assert.ok(Math.abs(boostedTravel / defaultTravel - 2) < .001, 'double thrust doubles early travel')
remix.event('reset')
remix.tick(0, null, 0)
assert.ok(extraRock(), 'restart preserves the edited layout')
console.log('Drift Belt Remix passed a seventh rock, doubled thrust and restart')
