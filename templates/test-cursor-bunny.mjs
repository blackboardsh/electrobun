// Exercise a built Spark browser SDK (SPARK_BROWSER_OUT) or the source checkout.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { pathToFileURL } from 'node:url'

const files = (root, names) => Object.fromEntries(names.map(name =>
  [name, readFileSync(resolve(root, name), 'utf8')]))
const source = files(resolve(import.meta.dirname, 'spark-cursor-bunny'), ['main.ts', 'artwork.ts'])
const kit = process.env.SPARK_BROWSER_OUT
const sdk = files(kit || resolve(import.meta.dirname, '../package/src/sdks/hop'), ['index.ts', 'thunder.ts'])
const snapshot = { assets: new Map(), supportsPointerPassthrough: true }

async function build() {
  if (!kit) {
    const { compile } = await import('../package/src/browser/hop/compiler.js')
    const { launch } = await import('../package/src/browser/hop/guest.js')
    return launch(await WebAssembly.compile(await compile(source, sdk)), snapshot)
  }

  // Staged builds expose the same functions through their worker entry points.
  const worker = name => pathToFileURL(resolve(kit, name))
  let reply
  globalThis.self = { location: worker('compiler.js'), postMessage(data) { reply = data } }
  await import(worker('compiler.js'))
  await self.onmessage({ data: { source, sdk, revision: 1 } })
  assert.ok(reply.module, reply.error)
  const module = reply.module
  await import(worker('guest.js'))
  return (event, args, fields, state) => {
    self.onmessage({ data: { event, args, fields, state, module: event === 'start' ? module : undefined, snapshot } })
    assert.ok(reply.commands, reply.error)
    return reply.commands
  }
}

const invoke = await build()
const start = invoke('start')
const value = kind => start.find(c => c.kind === kind)?.value
assert.deepEqual(value('size'), [144, 144])
for (const kind of ['transparent', 'alwaysOnTop', 'pointerPassthrough']) assert.equal(value(kind), true)
assert.equal(start.find(c => c.kind === 'window').name, 'Cursor Bunny')
assert.ok(start.some(c => c.kind === 'tray'))
const menu = (commands, handler) => commands.find(c => c.value?.handler === handler)
assert.equal(menu(start, 'togglePause').value.checked, false)

const metrics = { display: [1, 0, 0, 1280, 900, 0, 28, 1280, 816, 1, 1] }
let position, scene, moves = 0
function tick(cursor, count = 1, reduced = false) {
  metrics.cursor = cursor
  for (let i = 0; i < count; i++) {
    const args = [0.05, 1, 0, 0, 0, 0, 0, 0, 144, 144, +reduced, 288, 288]
    for (const cmd of invoke('frame', args, undefined, { metrics })) {
      if (cmd.kind === 'move') {
        position = cmd.value
        moves++
      } else {
        assert.equal(cmd.kind, 'frame')
        scene = cmd.value
        assert.ok(scene.background < 0)
        assert.ok(scene.draws.every(Number.isFinite))
      }
    }
  }
}

// Identify each painted part by its immutable texture dimensions.
function parts(width, height) {
  const result = []
  for (let i = 0; i < scene.draws.length; i += 48) {
    if (scene.draws[i + 39] === 2 * width && scene.draws[i + 43] === 2 * height)
      result.push(scene.draws.subarray(i, i + 48))
  }
  return result
}
const head = () => parts(74, 56)[0]
const hearts = () => parts(16, 16)
const dreams = () => parts(15, 14)

tick([400, 300])
assert.ok(position[0] + 72 > 400)
const first = position[0], standing = head()[13]
assert.ok(scene.updates.length > 0)
tick([700, 300])
assert.ok(position[0] > first && position[0] < 700 - 72)
assert.ok(head()[13] > standing)
assert.equal(scene.updates.length, 0)
tick([700, 300], 30)
const settled = moves
tick([700, 300], 8)
assert.equal(moves, settled)
// At sprint speed the dust and cotton tail trail behind both directions.
for (const direction of [1, -1]) {
  const origin = direction > 0 ? 700 : 950
  for (let i = 1; i <= 10; i++) tick([origin + direction * i * 25, 300])
  const trail = parts(21, 21)
  assert.equal(trail.length, 3)
  assert.ok(trail.every(part => part[12] * direction < 0))
  assert.equal(hearts().length, 0)
}
tick([1279, 898], 30)
assert.deepEqual(position, [1280 - 144, 844 - 144])
tick(undefined)
metrics.display = [2, -1280, 0, 1280, 900, -1280, 24, 1280, 830, 2, 0]
tick([-1279, 10])
assert.deepEqual(position, [-1280, 24])
tick([-640, 350], 12)
for (const x of [-639, -641, -638, -642]) tick([x, 350])
assert.equal(hearts().length, 0)
for (const x of [-580, -690, -580, -690, -580]) tick([x, 350])
assert.equal(hearts().length, 2)
tick([-580, 350], 125)
assert.equal(dreams().length, 2)
assert.equal(hearts().length, 0)
tick([-820, 450], 12)
assert.equal(dreams().length, 0)

assert.equal(menu(invoke('togglePause'), 'togglePause').value.checked, true)
const parked = moves
tick([-420, 200], 12)
assert.equal(moves, parked)
assert.equal(dreams().length, 2)
const snow = head(), medium = snow[0]
assert.match(menu(invoke('nextColor'), 'nextColor').name, /Honey/)
tick([-450, 210])
assert.notDeepEqual(head().subarray(40, 43), snow.subarray(40, 43))
invoke('nextSize')
tick([-450, 210])
assert.ok(head()[0] > medium)
invoke('nextSize')
tick([-450, 210])
assert.ok(head()[0] < medium)
assert.equal(moves, parked)
assert.equal(menu(invoke('togglePause'), 'togglePause').value.checked, false)
tick([-400, 200], 20, true)
assert.ok(moves > parked)
const resting = position
tick([-1000, 300], 1, true)
assert.ok(position[0] < resting[0] - 580)
console.log('Cursor Bunny passed launch, follow, edges, shake, nap, pause, color, size and reduced motion')
