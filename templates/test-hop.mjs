// Run with node after installing package/src/browser/hop's pinned dependencies.
import assert from 'node:assert/strict'
import { readFileSync, readdirSync, existsSync } from 'node:fs'
import { join } from 'node:path'
import { compile } from '../package/src/browser/hop/compiler.js'
import { launch } from '../package/src/browser/hop/guest.js'
import { portableTemplates } from './hop-catalog.mjs'

// Reference window sizes before the virtual desktop clamps them to fit.
// Bunny uses a fixed size inside the original range. Launcher starts expanded.
const referenceSizes = {
  clouds: [980,600], all: [1180,820], 'bun-ui': [640,620], 'zig-ui': [640,620], bunny: [160,160],
  'go-maze-wgpu': [1120,740], 'hello-world': [800,800], 'multi-window': [700,600],
  'multitab-browser': [1400,900], 'notes-app': [900,650], 'odin-alchemy-wgpu': [1160,760],
  'odin-fluid-wgpu': [1180,760], 'odin-jelly-bunny-wgpu': [1100,760],
  'odin-particles-wgpu': [1080,740], 'odin-tree-wgpu': [1120,740],
  'photo-booth': [1000,700], 'remote-web-app': [1100,760], 'rust-flock-wgpu': [800,540],
  'sqlite-crud': [700,600], 'ui-color-picker': [512,336], 'ui-launcher': [620,372],
  'ui-wgpu': [900,560], 'wgpu-babylon': [960,540], 'wgpu-mlp': [1040,780],
  'wgpu-threejs': [920,640], wgpu: [640,640], 'zig-wgpu': [1040,720],
}
for (const name of ['angular','react-tailwind-vite','solid','svelte','tailwind-vanilla','vanilla-vite','vue'])
  referenceSizes[name] = [900,700]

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
  assert.deepEqual(calls.find(([op]) => op === 'size')?.slice(1), referenceSizes[id])
  if (id === 'multi-window') {
    guest.first()
    guest.second()
    guest.closeFirst()
    guest.closeSecond()
    assert.deepEqual(calls.filter(([event]) => !['window','size'].includes(event)), [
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
for (const slug of [...legacy, "clouds"]) {
  const dir = 'hop-' + slug
  if (process.argv.length > 2 && !process.argv.slice(2).includes(slug)) continue
  try {
    const html = read(dir, 'view.html')
    assert.match(read(dir, 'electrobun.config.ts'), /mainProcess:\s*"hop"/)
    const sources = { 'main.ts': read(dir, 'main.ts') }
    if (existsSync(join(root,dir,'cube.ts'))) sources['cube.ts'] = read(dir,'cube.ts')
    if (existsSync(join(root,dir,'artwork.ts'))) sources['artwork.ts'] = read(dir,'artwork.ts')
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
    assert.deepEqual(startup.find(c => c.kind === 'size')?.value, referenceSizes[slug])
    if (slug === 'tray-app') {
      assert.ok(!startup.some(c => c.kind === 'window'))
      assert.deepEqual(startup.filter(c => c.kind === 'menu').map(c => c.name), ['Electrobun Docs','Colab','Electrobun Github'])
      assert.equal(invoke('docs')[0].name, 'https://electrobun.dev')
    } else assert.ok(startup.some(c => c.kind === 'window'))
    const tick = (x, y, down = 0) => invoke('frame', [.04,1.6,0,0,down,x,y,0])
    if (slug === 'wgpu-mlp') {
      // Label a diagonal as 7, then draw it on the independent test pad.
      invoke('digit7')
      for (const offset of [0,340]) {
        tick((offset+60)/330-1,.7,1)
        tick((offset+260)/330-1,-.7,1)
        const result = tick(0,0)
        if (!offset) assert.match(invoke('save').find(c => c.name === 'status').value,/Saved 7/)
        else assert.equal(result.find(c => c.name === 'guess').value,'7')
      }
      assert.equal(invoke('clearTest').find(c => c.name === 'guess').value,'–')
    }
    if (slug === 'clouds') {
      tick(0,.6,1)
      let eaten = false
      for (let i = 0; i < 60 && !eaten; i++)
        eaten = tick(0,.6).some(c => c.name === 'fed' && c.value === 1)
      assert.ok(eaten,'A sheep must reach the dropped apple')
    }
    if (slug === 'rust-flock-wgpu') {
      for (const side of [-1,1]) {
        let vertices
        for (let i = 0; i < 70; i++) vertices = tick(1.5*side,.35).find(c => c.kind === 'frame').value
        let sum = 0
        for (let i = 0; i < vertices.length; i += 7) sum += vertices[i]
        assert.ok(side*sum*7/vertices.length > .65,'Follow a cursor beyond the surface without dragging')
      }
    }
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
      if (slug !== 'hello-world') for (const [, name] of sources['main.ts'].matchAll(/from "\.\/(\w+)"/g))
        assert.ok(sources[name + '.ts'], 'Missing module ' + name)
    }
    console.log(dir, binary.length, 'bytes')
  } catch (error) {
    console.error(dir, error.message)
    broken.push(dir)
  }
}
assert.deepEqual(broken, [])
