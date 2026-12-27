import { socketImports } from './sockets.js'
// Exercise the actual import gate without executing guest actions.
import { strict as assert } from 'node:assert'
import { readFileSync } from 'node:fs'
import { compile } from './compiler.js'
import { launch } from './guest.js'
import { desktopImports } from './desktop.js'
import { networkImports } from './network.js'

const read = (path) => readFileSync(new URL(path, import.meta.url), 'utf8')
const sdk = ['index.ts', 'thunder.ts', 'thumper.ts', 'lifecycle.ts', 'save-as.ts', 'file-drag.ts']
  .map((file) => read('../../sdks/hop/' + file))
  .join('\n')
const names = new Set(
  Array.from(sdk.matchAll(/@external\(\s*"hop",\s*"(\w+)"\)/g), (m) => m[1]),
)
const native = read('../../hop/native/main.zig')
const bindings = new Set(
  Array.from(native.matchAll(/"hop",\s*"(\w+)"/g), (m) => m[1]),
)
assert.ok(names.has('pass') && names.has('openWindow'))
assert.deepEqual(
  bindings,
  names,
  'Check native binding registrations and platform guards',
)

async function probe(imports) {
  const declarations = imports.map(
    (name, i) =>
      `@external("hop", "${name}") declare function call${i}(): void`,
  )
  const calls = imports.map((_, i) => `call${i}()`)
  const bytes = await compile(
    declarations.join('\n') +
      '\nexport function probe(): void { ' +
      calls.join(';') +
      ' }',
    {},
  )
  const module = await WebAssembly.compile(bytes)
  assert.deepEqual(
    new Set(
      WebAssembly.Module.imports(module)
        .filter((i) => i.module === 'hop')
        .map((i) => i.name),
    ),
    new Set(imports),
  )
  return module
}
// A simulated desktop cannot claim ownership, run sidecars or receive
// real native launches. It can report unsupported lifecycle operations.
const nativeOnly = new Set(['claimInstance', 'releaseInstance', 'onLaunch', 'launchEventJSON', 'sidecar'])
for (const name of nativeOnly) {
  assert.ok(names.has(name))
  const module = await probe([name])
  assert.throws(() => launch(module), /Unsupported import/)
  assert.throws(() => launch(module, { assets: new Map() }), /Unsupported import/)
}
launch(await probe([...names].filter(name => !nativeOnly.has(name))), { assets: new Map() })
// Every capability supplied by the desktop adapter must fail to link
// without a desktop snapshot, even when the SDK grows new host functions.
const desktop = desktopImports(
  () => {},
  () => {},
  () => {},
  { assets: new Map(), files: new Map() },
)
const network = networkImports(null, () => {}, () => {})
for (const name of Object.keys({ ...desktop.methods, ...socketImports, ...network })) {
  assert.ok(names.has(name), 'Missing SDK declaration for ' + name)
  const module = await probe([name])
  assert.throws(() => launch(module), /Unsupported import/)
}
const trayGuest = await compile(
  `import { Tray } from "electrobun"
   let icon!: Tray
   export function start(): void {
     icon = new Tray("Sample", "click")
     if (!icon.exists() || icon.setMenu('[{"action":42}]')) unreachable()
   }
   export function click(id: i32): void {
     if (Tray.action(id) != "menu-event" || !icon.remove()) unreachable()
   }`,
  { 'index.ts': read('../../sdks/hop/index.ts') },
)
const trayModule = await WebAssembly.compile(trayGuest)
assert.throws(() => launch(trayModule), /Unsupported import: hop\./)
const trayRun = launch(trayModule, { assets: new Map() })
const trayId = trayRun('start')[0].name
const trayClick = () => trayRun('click', [trayId], undefined, {
  trayEvent: { id: trayId, action: 'menu-event' },
})
assert.equal(trayClick()[0].value.op, 4)
assert.deepEqual(trayClick(), [], 'Removed tray must ignore stale clicks')
for (const native of [false, true]) {
  const wasm = await compile(
    'export function platform(): bool { return isDefined(SPARK_NATIVE) }',
    {},
    undefined,
    { native },
  )
  const { instance } = await WebAssembly.instantiate(wasm)
  assert.equal(instance.exports.platform(), Number(native))
}
console.log(
  names.size,
  'Spark SDK import names checked against native registrations and browser linker',
)
await import('./test-storage.mjs')

// Delivery goes back through the worker queue. A timeout can be cancelled
// after waking up but before that queue reaches its callback.
const timerModule = await compile(`
import { setTimeout, clearTimeout, setInterval, clearInterval, signal } from "electrobun"
let interval = 0
let once = 0
export function start(): void {
  once = setTimeout("stale", 1)
  interval = setInterval("tick", 1)
}
export function cancel(): void { clearTimeout(once) }
export function stale(): void { unreachable() }
export function tick(): void {
  clearInterval(interval)
  signal("tick", 1)
}`, { 'index.ts': read('../../sdks/hop/index.ts') })
const timers = launch(await WebAssembly.compile(timerModule), { assets: new Map() })
const fired = []
globalThis.self = { postMessage({ timerComplete }) { fired.push(timerComplete) } }
timers('start')
await new Promise(resolve => setTimeout(resolve, 40))
assert.deepEqual(fired, [1, 2])
timers('cancel')
assert.deepEqual(timers('@timer', [1]), [])
assert.equal(timers('@timer', [2])[0].name, 'tick')
await new Promise(resolve => setTimeout(resolve, 40))
assert.deepEqual(fired, [1, 2])
delete globalThis.self

// Socket declarations remain linkable in Spark OS, with an explicit
// unsupported return code. A Remix cannot import them at all.
const socketGuest = await compile(`
import {socketConnect, socketSend, socketSendBytes, socketClose, socketBytes, socketText, signal} from 'electrobun'
export function start():void {
  const id=socketConnect('wss://example.test/', 'onSocket')
  if(id || socketSend(id, 'hello') || socketSendBytes(id, new Uint8Array(2)) ||
     socketText(id).length || socketBytes(id).length) unreachable()
  socketClose(id)
  signal('unsupported', 1)
}`, { 'index.ts': read('../../sdks/hop/index.ts') })
const socketModule = await WebAssembly.compile(socketGuest)
assert.equal(launch(socketModule, { assets: new Map() })('start')[0].name, 'unsupported')
assert.throws(() => launch(socketModule), /Unsupported import/)

// Exercise a real guest against the preview and a simulated native event.
// Neither test touches the OS notification center.
const notificationModule = await WebAssembly.compile(await compile(`
import { notificationCapabilities, onNotificationClick, showNotificationWithOptions,
  getNotificationClick } from 'electrobun'
export function start(): void {
  if (getNotificationClick() != null) unreachable()
  if (notificationCapabilities.clickEvents != onNotificationClick("clicked")) unreachable()
  if (notificationCapabilities.foregroundPresentation != notificationCapabilities.clickEvents) unreachable()
  if (!showNotificationWithOptions('{"title":"Ready","body":"Done","subtitle":"Jobs","id":"import"}')) unreachable()
}
export function clicked(): void {
  const event = getNotificationClick()
  if (!event || event.id != "import" || event.actionIdentifier != "default" ||
      event.dataJson != '{"file":"東京"}') unreachable()
}
export function invalid(): void {
  if (showNotificationWithOptions('{"title":"Ready","id":""}') ||
      showNotificationWithOptions('{"id":"missing-title"}') ||
      showNotificationWithOptions('not-json')) unreachable()
}
`, { 'index.ts': read('../../sdks/hop/index.ts') }))
const previewNotifications = launch(notificationModule, { assets: new Map() })
assert.deepEqual(previewNotifications('start'), [{ kind: 'notify', name: 'Ready', value: 'Jobs\nDone' }])
assert.deepEqual(previewNotifications('invalid'), [])
let click
const simulated = await WebAssembly.instantiate(notificationModule, {
  env: { abort: () => assert.fail('unexpected guest abort') },
  hop: {
    notificationCapabilities: () => 3,
    onNotificationClick: () => 1,
    showNotificationWithOptions: () => 1,
    notificationClick(field, ptr, capacity) {
      if (!click) return 0
      const bytes = new TextEncoder().encode(click[field])
      if (capacity) {
        assert.equal(bytes.length, capacity)
        new Uint8Array(simulated.exports.memory.buffer, ptr, capacity).set(bytes)
      }
      return bytes.length
    },
  },
})
simulated.exports.start()
click = ['import', 'default', '{"file":"東京"}']
simulated.exports.clicked()

// Call the raw host import as a guest could, bypassing AssemblyScript checks.
{
  const commands = []
  const { browserView } = desktopImports(
    () => {},
    value => value,
    command => commands.push(command),
    {},
  ).methods
  const id = browserView(0, 0, 'views://mainview/page.html', 0)
  assert.ok(id > 0)
  const rect = { x: -40, y: 4, width: 100, height: 52 }
  for (const input of [
    '{', '{}', '[null]', JSON.stringify(Array(33).fill(rect)),
    ...[{ x: -32769 }, { y: 0.5 }, { width: 0 }, { height: '1' }].map(
      values => JSON.stringify([{ ...rect, ...values }]),
    ),
  ]) assert.equal(browserView(28, id, input, 0), 0)
  assert.equal(commands.length, 1)
  assert.equal(browserView(28, id, JSON.stringify([rect]), 0), 1)
  assert.deepEqual(commands.at(-1).value.mask, [[-40, 4, 60, 56]])
  assert.equal(browserView(28, id, '[]', 0), 1)
  assert.deepEqual(commands.at(-1).value.mask, [])
  assert.equal(browserView(6, id, '', 0), 1)
  assert.equal(browserView(28, id, '[]', 0), 0)
}
await import('./test-lifecycle.mjs')
await import('./test-view-lifecycle.mjs')
