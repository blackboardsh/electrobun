import { createHash } from 'node:crypto'
// Run with node after installing package/src/browser/hop's pinned dependencies.
import assert from 'node:assert/strict'
import { readFileSync, existsSync } from 'node:fs'
import { join } from 'node:path'
import { compile } from '../package/src/browser/hop/compiler.js'
import { launch } from '../package/src/browser/hop/guest.js'
import { portableTemplates } from './hop-catalog.mjs'
import { desktopTemplateIds, mobileOnlyTemplateIds } from './desktop-catalog.mjs'

// Reference window sizes before the virtual desktop clamps them to fit.
// Bunny uses a fixed size inside the original range. Launcher starts expanded.
const referenceSizes = {
  "ui-kitchen-sink": [900,650], clouds: [980,600], all: [1180,820], 'bun-ui': [640,620], 'zig-ui': [640,620], bunny: [160,160],
  'drift-belt': [960,616], 'moonfall': [1040,648], 'prism-break': [900,680],
  'rally-club': [1000,664], 'cursor-bunny': [144,144], 'light-garden': [888,788],
  'go-maze-wgpu': [1120,740], 'hello-world': [800,800], 'multi-window': [700,600],
  'multitab-browser': [1400,900], 'notes-app': [900,650], 'odin-alchemy-wgpu': [1160,760],
  'odin-fluid-wgpu': [1180,760], 'odin-jelly-bunny-wgpu': [1100,760],
  'odin-particles-wgpu': [1080,740], 'odin-tree-wgpu': [1120,740],
  'photo-booth': [1000,700], 'remote-web-app': [1100,760], 'rust-flock-wgpu': [1120,740],
  'sqlite-crud': [700,600], 'ui-color-picker': [512,336], 'ui-launcher': [620,372],
  'ui-wgpu': [900,560], 'wgpu-babylon': [960,540], 'wgpu-mlp': [1040,780],
  'wgpu-threejs': [920,640], wgpu: [640,640], 'zig-wgpu': [1040,720],
}
for (const name of ['angular','react-tailwind-vite','solid','svelte','tailwind-vanilla','vanilla-vite','vue'])
  referenceSizes[name] = [900,700]

// Run the exact same native module against each platform selector. Inspect
// the bytes that reach the native ABI before handing them to a graphics driver.
function checkNativeClouds(module, backend, expectedForm) {
  let guest, frames = 0, form
  let waiting = false, requests = 0, keys = 0
  const programs = new Set()
  const bits = n => new Int32Array(new Float32Array([n]).buffer)[0]
  const hop = {
    window() {}, size() {}, signal() {}, text() {}, setValue() {}, readValue() { return 0 },
    uiWindow(op, id) {
      assert.equal(id, 0)
      assert.ok(op === 7 || op === 8)
      waiting = op === 7
      if (!waiting) requests++
      return 1
    },
    input(channel) {
      if (channel === 2) return keys
      const values = {3: 980, 4: 600, 6: 980, 7: 600, 10: backend}
      return bits(values[channel] ?? 0)
    },
    pass(op, slot, ptr, len) {
      const memory = guest.memory.buffer
      if (op === 5) frames++
      if (op === 1 && slot === 1)
        form = createHash('sha256').update(new Uint8Array(memory, ptr, len)).digest('hex')
      if (op !== 0 && op !== 6) return
      programs.add(op + '/' + slot)
      const text = new TextDecoder('utf-16le').decode(new Uint8Array(memory, ptr, len * 2))
      if (backend === 0) return assert.match(text, /metal_stdlib/)
      assert.ok(len <= 262144)
      const packet = Buffer.from(text, 'base64')
      assert.equal(packet.toString('ascii', 0, 4), backend === 1 ? 'TVK1' : 'TDX1')
      assert.equal(packet[4], op === 6 ? 0 : [0, 1, 5].includes(slot) ? 4 : 1)
      assert.ok(packet[5] <= 64 && packet[6] <= 8)
      const header = 8 + 40 * (packet[5] + packet[6])
      const bindings = new Set()
      for (let i = 8 + 40 * packet[5]; i < header; i += 40) {
        const binding = packet.readUInt32LE(i + 36)
        assert.ok(binding > 0 && binding <= 8 && !bindings.has(binding))
        bindings.add(binding)
      }
      if (backend === 1) assert.equal(packet.readUInt32LE(header), 0x07230203)
      else assert.match(packet.toString('utf8', header), /SPIRV_Cross_Output main\(/)
    },
  }
  guest = new WebAssembly.Instance(module, { hop, env: { abort() { assert.fail('Clouds aborted') } } }).exports
  guest.start()
  const tick = () => {
    assert.equal(waiting, false, 'guest requested sleep before finishing its work')
    guest.frame(.04, 980 / 600, 0, 0, 0)
  }
  for (let i = 0; i < 32 && !frames; i++) tick()
  assert.equal(frames, 1)
  assert.equal(form, expectedForm)
  guest.ellipsoids()
  tick()
  assert.equal(frames, 2)
  assert.deepEqual(programs, new Set(['0/0', '0/1', '0/2', '0/3', '0/4', '0/5', '6/4']))
  guest.toggle()
  for (let i = 0; i < 16; ++i) tick()
  assert.equal(frames, 18)
  assert.ok(waiting)
  waiting = false // Hover wakes the frame without changing the picture.
  tick()
  assert.ok(waiting && frames === 18)
  waiting = false
  keys = 32 // Hold W. Keep moving without repeated input messages.
  for (let i = 0; i < 18; ++i) tick()
  assert.equal(frames, 36)
  keys = 0
  for (let i = 0; i < 15; ++i) tick()
  assert.ok(waiting)
  guest.composite()
  assert.equal(requests, 1)
  for (let i = 0; i < 16; ++i) tick()
  assert.ok(waiting)
  guest.toggle()
  assert.equal(requests, 2)
  tick()
  assert.ok(!waiting && frames === 68)
}

// Exercise the desktop bindings in a harness. The browser sandbox must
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
// Exercise every Spark starter, including Spark-only projects. Keep the pairing
// check for legacy starters so a missing port cannot silently drop out of CI.
const ids = desktopTemplateIds(root)
const legacy = ids.filter(name => !name.startsWith('spark-') && name !== 'rust-bvh')
const desktop = ids.filter(name => name.startsWith('spark-')).map(name => name.slice(6))
for (const slug of legacy) assert.ok(desktop.includes(slug), 'Missing Spark counterpart for ' + slug)
const broken = []
const mobileTemplates = portableTemplates.filter(t => mobileOnlyTemplateIds.includes(t.id)).map(t => t.id.slice(6))
assert.deepEqual(mobileTemplates.slice().sort(), ['mobile', 'mobile-kitchen-sink', 'mobile-notes'])
const slugs = [...desktop, ...mobileTemplates]
for (const target of process.argv.slice(2)) assert.ok(slugs.includes(target), 'Unknown template ' + target)
for (const slug of slugs) {
  const dir = 'spark-' + slug
  if (process.argv.length > 2 && !process.argv.slice(2).includes(slug)) continue
  try {
    const html = read(dir, 'view.html')
    assert.match(read(dir, 'electrobun.config.ts'), /mainProcess:\s*"spark"/)
    const sources = { 'main.ts': read(dir, 'main.ts') }
    if (existsSync(join(root,dir,'cube.ts'))) sources['cube.ts'] = read(dir,'cube.ts')
    if (existsSync(join(root,dir,'artwork.ts'))) sources['artwork.ts'] = read(dir,'artwork.ts')
    if (existsSync(join(root,dir,'shaders.ts'))) sources['shaders.ts'] = read(dir,'shaders.ts')
    const mobile = mobileTemplates.includes(slug)
    const binary = await compile(sources, mobile ? {
      ...sdk, 'index.ts': sdk['index.ts'] + '\nexport function shareText(text:string):void { openExternal("spark-share:" + text) }\n',
    } : sdk)
    const module = new WebAssembly.Module(binary)
    const exports = WebAssembly.Module.exports(module).map(e => e.name)
    assert.ok(exports.includes('start'))
    for (const [, handler] of html.matchAll(/on(?:click|input)=\{(\w+)\}/g)) assert.ok(exports.includes(handler), handler)
    if (mobile) {
      const invoke = launch(module, {files:new Map()})
      const startup = invoke('start')
      assert.ok(startup.find(c => c.kind === 'window')?.name)
      if (slug === 'mobile') {
        assert.equal(invoke('bump')[0].value, 1)
        assert.equal(invoke('reset')[0].value, 0)
      }
      if (slug === 'mobile-notes') {
        assert.equal(invoke('share', [], new Map([['draft', new TextEncoder().encode('Pocket')]]))[0].name, 'spark-share:Pocket')
      }
      if (slug === 'mobile-kitchen-sink') {
        assert.equal(invoke('share', [], new Map([['message', new TextEncoder().encode('Hi')]]))[0].name, 'spark-share:Hi')
        assert.equal(invoke('onResume')[0].value, 'Resumed 1')
      }
      console.log(dir, binary.length, 'bytes (mobile)')
      continue
    }
    if (['multi-window', 'ui-launcher', 'ui-color-picker'].includes(slug)) {
      // Require a virtual desktop and keep a plain worker free of OS imports.
      const virtual = launch(module, {assets:new Map()})
      const startup = virtual('start', [], new Map(), {names:['Calculator']})
      assert.deepEqual(startup.find(c=>c.kind==='size')?.value,referenceSizes[slug])
      desktopTest(slug, module)
      console.log(dir, binary.length, 'bytes (native imports)')
      continue
    }
    if (slug === 'bvh') {
      const guest = launch(module)
      assert.match(guest('start').find(c => c.name === 'status').value, /Requires a Thunder/)
      assert.equal(guest('frame', [.016,1,0,0,0])[0].kind, 'frame')
      const native = new WebAssembly.Module(await compile(sources,sdk,()=>null,{native:true,optimize:true}))
      assert.ok(WebAssembly.Module.imports(native).some(i => i.name === 'rayCommand'))
      console.log(dir, binary.length, 'bytes (Metal ray queries)')
      continue
    }
    if (slug === 'ui-kitchen-sink') {
      const {checkStudio}=await import('../kitchen/scripts/component-studio.mjs')
      const css=read(dir,'style.css')
      assert.ok(css.startsWith(read('../package/src/ui-core/src/components','electrobun.css')))
      checkStudio(module,html,css,process.env.STUDIO_UI || join(root,'../package/src/ui-core/zig-out/browser'))
    }
    const browser = slug === 'multitab-browser'
    if (browser) assert.throws(() => launch(module), /Unsupported import/)
    const tasks = slug === 'bun-ui'
    if (tasks) assert.throws(() => launch(module), /Unsupported import: hop.file/)
    const companion = slug === 'cursor-bunny'
    if (companion) assert.throws(() => launch(module), /Unsupported import/)
    const invoke = launch(module, browser ? {reader:true} : tasks ? {files:new Map()} :
      companion ? {assets:new Map(), supportsPointerPassthrough:true} : undefined)
    const startup = invoke('start')
    assert.deepEqual(startup.find(c => c.kind === 'size')?.value, referenceSizes[slug])
    if (browser) {
      const handles = {latest:0, windows:new Map([[0, {flags:3, frame:[30,20,1400,900]}]])}
      const views = name => invoke(name, [], new Map(), {handles}).filter(c => c.kind === 'browserView').map(c => c.value)
      assert.equal(views('mounted').length,0,'local New tab does not load a remote page')
      const renderTab = () => invoke('frame',[.016,1.75,0,0,0,0,0,0,1400,800]).find(c => c.kind === 'frame')
      for (let i = 0; i < 4; ++i) assert.ok(renderTab()?.value.draws.length, 'active New tab draws the sunset')
      const ready = views('randomArticle')
      assert.equal(renderTab(), undefined, 'remote page suspends the backdrop')
      assert.equal(ready.find(c => c.op === 1)?.text, '0,100,1400,800')
      assert.deepEqual(views('toggleMenu').find(c => c.op === 28)?.mask, [[0,0,228,208]])
      assert.deepEqual(views('toggleMenu').find(c => c.op === 28)?.mask, [])
      assert.ok(!views('add').some(c => c.op === 0))
      assert.ok(renderTab()?.value.draws.length, 'adding a tab resumes the backdrop')
      assert.equal(views('home').find(c => c.op === 0)?.id, 2)
      assert.ok(!views('first').some(c => c.op === 0), 'return to the same live tab')
    }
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
        tick((offset+60)/404-1,.7,1)
        tick((offset+260)/404-1,-.7,1)
        const result = tick(0,0)
        if (!offset) assert.match(invoke('save').findLast(c => c.name === 'status').value,/Saved 7/)
        else assert.equal(result.find(c => c.name === 'guess').value,'7')
      }
      assert.equal(invoke('clearTest').find(c => c.name === 'guess').value,'–')
    }
    if (slug === 'clouds') {
      let result
      for(let i=0;i<8;i++) result=tick(0,0)
      const ops=result.find(c=>c.kind==='frame').value.passes
      const digest=slot=>createHash('sha256').update(ops.find(o=>o.op===1&&o.slot===slot).data).digest('hex')
      // Cloud Lab ca81df11 cells.dat and buildForm('cumulus',18).data
      assert.equal(digest(0),'1f62e8a3113dd96e9e565e914339633fea536b6f9561971172fab699b1928daf')
      assert.equal(digest(1),'fcca218d91ffe13df0048a9dbff10edd98c67c6c859945461f86d3b73a5c59ca')
      assert.deepEqual(ops.filter(o=>o.op===4).map(o=>o.slot),[0,1,2,3])
      // Verify each native shader set and check that the incremental voxelizer
      // finishes with the same formation as the single browser build.
      const nativeBytes = await compile(sources, sdk, undefined, {native:true, optimize:true})
      const native = new WebAssembly.Module(nativeBytes)
      for (const backend of [0, 1, 2]) checkNativeClouds(native, backend, digest(1))
      const steady=tick(0,0).find(c=>c.kind==='frame').value.passes
      assert.ok(steady.every(o=>o.op===3 || o.op===4))
      assert.deepEqual(steady.filter(o=>o.op===4).map(o=>o.slot),[2,3])
      assert.equal(invoke('toggle')[0].value,'Play')
      for(let i=0;i<16;i++){
        const frame=tick(0,0).find(c=>c.kind==='frame').value.passes
        assert.equal(frame.find(o=>o.op===4).args[0],4+i%2)
      }
      assert.deepEqual(tick(0,0),[])
      assert.equal(invoke('toggle')[0].value,'Pause')
      const input = (dx=0,dy=0,keys=0,wheel=0,pressed=0) => {
        const events = invoke('frame',[1/60,1.6,dx,dy,pressed,.25,.2,keys,960,600,0,960,600,wheel])
        return events.find(c=>c.kind==='frame').value.passes
      }
      const vec = (ops,name) => ops.find(o=>o.op===3 && o.data===name).args.slice(0,3)
      invoke('reset')
      const base = input()
      const rotated = input(96,30,0,0,1)
      assert.notDeepEqual(vec(base,'eye'),vec(rotated,'eye'))
      const zoomed = input(0,0,0,-90)
      assert.notDeepEqual(vec(rotated,'eye'),vec(zoomed,'eye'))
      invoke('sun')
      const lit = input(0,0,0,0,1)
      assert.notDeepEqual(vec(zoomed,'sun'),vec(lit,'sun'))
      assert.deepEqual(lit.filter(o=>o.op===4).map(o=>o.slot),[1,2,3])
      const moved = input(0,0,32)
      assert.notDeepEqual(vec(lit,'eye'),vec(moved,'eye'))
    }
    if (slug === 'rust-flock-wgpu') {
      const birds = (x,y) => tick(x,y).find(c => c.kind === 'frame').value
      const first = birds(0,0)
      assert.equal(first.length,400*3*7)
      // The original highlights the repulsion zone and leaves distant birds blue.
      let hot = 0
      for (let i=0; i<first.length; i+=21) if (first[i+4]>.6) hot++
      assert.ok(hot>10 && hot<100)
      for (let i=0;i<10;i++) birds(1.15,0)
      const outside = birds(1.15,0)
      assert.ok(outside.some((v,i) => i%21===4 && v>.6))
      assert.ok(outside.filter((v,i) => i%21===0 && v<0).length>135)
    }
    const draw = () => {
      const frame = invoke('frame', [1 / 60, 1.4, 3, 5, 1]).find(c => c.kind === 'frame')
      assert.ok(frame)
      assert.ok(frame.value.length || frame.value.draws?.length || frame.value.passes?.length)
      return frame
    }
    // Tab Browser's conditional surface is exercised above with its real bounds.
    const graphics = !browser && html.includes('<gpuview')
    if (graphics) for (let i = 0; i < 4; i++) draw()
    for (const [, fn] of html.matchAll(/on(?:click|input)=\{(\w+)\}/g)) {
      invoke(fn)
      if (slug === 'clouds' && fn === 'toggle') {
        draw()
        invoke(fn)
      }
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
