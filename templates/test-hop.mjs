// Run with node after installing package/src/browser/hop's pinned dependencies.
import assert from 'node:assert/strict'
import { readFileSync, readdirSync, existsSync } from 'node:fs'
import { join } from 'node:path'
import { compile } from '../package/src/browser/hop/compiler.js'
import { launch } from '../package/src/browser/hop/guest.js'
import { portableTemplates } from './hop-catalog.mjs'

// Exercise the native-only bindings in a harness. The browser sandbox must
// reject these imports even when the guest never invokes them.
function desktopTest(id, module) {
  assert.throws(() => launch(module), /Unsupported import/)
  const calls = []
  let guest
  const readString = ptr => {
    const memory = guest.memory.buffer
    const bytes = new DataView(memory).getUint32(ptr - 4, true)
    return new TextDecoder('utf-16le').decode(new Uint8Array(memory, ptr, bytes))
  }
  let query = '(42*3)+1'
  function put(value, ptr, max) {
    const bytes = new TextEncoder().encode(value)
    assert.ok(bytes.length <= max)
    new Uint8Array(guest.memory.buffer, ptr, bytes.length).set(bytes)
    return bytes.length
  }
  const record = op => (...args) => calls.push([op,...args.map(readString)])
  guest = new WebAssembly.Instance(module, {
    env: { abort() { assert.fail('AssemblyScript abort') } },
    hop: {
      window: record('window'), tray: record('tray'),
      text: record('text'), signal() {},
      size: (...args) => calls.push(['size', ...args]),
      alwaysOnTop() {}, transparent() {}, shortcut: record('shortcut'),
      show: record('show'), hide: record('hide'), sampleColor: record('sample'),
      openWindow: record('open'), closeWindow: record('close'),
      launchApplication: record('launch'), clipboardWriteText: record('copy'),
      applications: (ptr,max) => put('Finder\nCalculator',ptr,max),
      readValue: (key,ptr,max) => put(query,ptr,max),
    },
  }).exports
  guest.start()
  if (id === 'multi-window') {
    guest.first()
    guest.second()
    guest.closeFirst()
    guest.closeSecond()
    assert.deepEqual(calls.filter(([event]) => event !== 'window'), [
      ['open', 'Canvas', 'views://mainview/canvas.html'],
      ['open', 'Inspector', 'views://mainview/inspector.html'],
      ['close', 'Canvas'], ['close','Inspector'],
    ])
  } else if (id === 'ui-color-picker') {
    guest.pick()
    assert.deepEqual(calls.at(-1), ['sample', 'picked'])
    guest.picked(0x3399cc)
    guest.copyHex()
    guest.copyRGB()
    guest.copyRGBA()
    guest.copyHSL()
    assert.deepEqual(calls.filter(([op]) => op === 'copy'), [
      ['copy', '#3399CC'], ['copy', 'rgb(51, 153, 204)'],
      ['copy', 'rgba(51, 153, 204, 1)'], ['copy', 'hsl(200, 60%, 50%)'],
    ])
    guest.image()
    assert.deepEqual(calls.at(-1), ['open', 'Sample image', 'views://mainview/index.html'])
  } else {
    guest.search()
    guest.open0()
    assert.deepEqual(calls.at(-1), ['copy', '127.0'])
    query = 'cltr'
    guest.search()
    guest.open0()
    assert.deepEqual(calls.at(-1), ['launch', 'Calculator'])
  }
}

const root = import.meta.dirname
const read = (...path) => readFileSync(join(root, ...path), 'utf8')
const sdk = Object.fromEntries(['index.ts','thunder.ts','thumper.ts'].map(file =>
  [file, read('../package/src/sdks/hop', file)]))
const legacy = readdirSync(root).filter(name =>
  !name.startsWith('hop-') && existsSync(join(root, name, 'electrobun.config.ts')))
const broken = []
for (const slug of legacy) {
  const dir = 'hop-' + slug
  if (process.argv.length > 2 && !process.argv.slice(2).includes(slug)) continue
  try {
    const html = read(dir, 'view.html')
    assert.match(read(dir, 'electrobun.config.ts'), /mainProcess:\s*"hop"/)
    const sources = { 'main.ts': read(dir, 'main.ts') }
    if (existsSync(join(root,dir,'cube.ts'))) sources['cube.ts'] = read(dir,'cube.ts')
    const binary = await compile(sources, sdk)
    const module = new WebAssembly.Module(binary)
    const exports = WebAssembly.Module.exports(module).map(e => e.name)
    assert.ok(exports.includes('start'))
    for (const [, handler] of html.matchAll(/on(?:click|input)=\{(\w+)\}/g)) assert.ok(exports.includes(handler), handler)
    if (['multi-window', 'ui-launcher', 'ui-color-picker'].includes(slug)) {
      // Native-only imports. Never give browser guests ambient system access.
      desktopTest(slug, module)
      console.log(dir, binary.length, 'bytes (native imports)')
      continue
    }
    const invoke = launch(module)
    const startup = invoke('start')
    assert.ok(startup.some(c => c.kind === 'window'))
    const draw = () => {
      const frame = invoke('frame', [1 / 60, 1.4, 3, 5, 1]).find(c => c.kind === 'frame')
      assert.ok(frame)
      assert.ok(frame.value.length || frame.value.draws?.length)
      return frame
    }
    const graphics = html.includes('<gpuview')
    if (graphics) for (let i = 0; i < 4; i++) draw()
    for (const [, fn] of html.matchAll(/on(?:click|input)=\{(\w+)\}/g)) {
      invoke(fn)
      if (graphics) draw()
    }
    if (portableTemplates.some(t => t.id === dir)) {
      assert.doesNotMatch(html, /views:\/\//)
      if (slug !== 'hello-world') assert.doesNotMatch(sources['main.ts'], /from "\.\//, 'Must ship one self-contained file')
    }
    console.log(dir, binary.length, 'bytes')
  } catch (error) {
    console.error(dir, error.message)
    broken.push(dir)
  }
}
assert.deepEqual(broken, [])
