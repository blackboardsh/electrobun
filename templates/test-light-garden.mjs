// Validate the actual ink, shadow and mesh data submitted to Thunder.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from '../package/src/browser/hop/compiler.js'
import { launch } from '../package/src/browser/hop/guest.js'

const read = (root, files) => Object.fromEntries(files.map(file =>
  [file, readFileSync(new URL(root + file, import.meta.url), 'utf8')]))
const source = read('./spark-light-garden/', ['main.ts','artwork.ts'])
const sdk = read('../package/src/sdks/hop/', ['index.ts','thunder.ts','thumper.ts'])

const imports = new Set(['env.abort', 'hop.input', 'hop.resource', 'hop.indexed',
  'hop.window', 'hop.size', 'hop.text', 'hop.signal'])
async function exercise(main, moonX, native = false) {
  const binary = await compile({ ...source, 'main.ts': main }, sdk, undefined, { optimize:true, native })
  const module = await WebAssembly.compile(binary)
  for (const entry of WebAssembly.Module.imports(module)) {
    const name = entry.module + '.' + entry.name
    assert.ok(entry.kind === 'function' && imports.has(name), 'Unexpected Remix import ' + name)
  }
  const guest = launch(module)
  let pixels, field, ui = {}
  const run = (name, args) => {
    let frame
    for (const c of guest(name, args)) {
      if (c.kind === 'signal') ui[c.name] = c.value
      if (c.kind !== 'frame' || !c.value.draws) continue
      frame = c.value
      assert.equal(frame.draws.length, 96, 'field and material layer')
      for (const u of frame.updates) {
        if (u.pixels) pixels = u.pixels
        if (u.vertices?.length === 64*64*11) field = u.vertices
      }
    }
    return frame
  }
  const tick = (x=0,y=0,buttons=0,aspect=1) =>
    run('frame', [1/60,aspect,0,0,buttons&1,x,y,0,0,0,0,0,0,0,buttons&2])
  const settle = () => {
    for(let i=0;i<16;i++) tick()
    assert.equal(tick().updates.length,0,'Retain both layers when idle')
    assert.equal(pixels.length,256*256*4)
    assert.equal(field.length,64*64*11)
  }
  const at = (x,y) => [...pixels.slice((x+y*256)*4, (x+y*256+1)*4)]
  const red = (x,y) => field[(y*64+x)*11+3]
  run('start')
  settle()
  const pond = pixels
  assert.equal(ui.pond, 1)
  assert.deepEqual(at(moonX-17,58),[255,240,186,255],'Crescent')
  assert.deepEqual(at(moonX,175),[255,175,74,255],'Reflection below the crescent')
  assert.ok(red((moonX-17)>>2,14) > .9,'Light field follows the moon')
  run('hall')
  settle()
  assert.ok(pixels.some((p,i) => p !== pond[i]))
  run('blank')
  settle()
  assert.ok(pixels.every(p => p === 0))
  tick(.88,0,1,2) // letterbox
  tick()
  assert.equal(ui.noUndo,1)
  const ambient = red(46,32)
  run('wide')
  tick(-.25,0,1,2)
  assert.deepEqual(at(64,128),[255,175,74,255])
  settle()
  const lit = red(46,32)
  assert.ok(lit > ambient+.02)
  run('wall')
  tick(0,-.88,1)
  tick(0,.88,1) // this edit arrives while the first solve is still running
  settle()
  assert.deepEqual(at(128,128),[19,19,42,255])
  assert.ok(red(46,32) < lit-.02,'Opaque wall casts a shadow')
  run('undo')
  settle()
  assert.equal(red(46,32),lit,'One undo reverts one continuous stroke')
  run('toggle')
  assert.equal(ui.display,'Show lighting')
  tick(-.5,0,2)
  assert.deepEqual(at(64,128),[0,0,0,0])
  run('toggle')
  settle()
  assert.equal(red(46,32),ambient)
  run('blossom')
  tick(.2,.2,1)
  run('pond')
  settle()
  assert.equal(ui.noUndo,1)
  assert.deepEqual(pixels,pond,'Changing scenes discards the in-flight field and restores the artwork')
  for(const tool of ['fine','iris','medium','turquoise','mist','eraser']) {
    run(tool)
    tick(.5,.5,1)
    tick()
  }
  run('reset')
  settle()
  assert.deepEqual(pixels,pond)
  return { ambient, lit }
}

const main = source['main.ts']
const original = await exercise(main, 155)
assert.deepEqual(await exercise(main, 155, true), original)

// Recompile the README edit. Compare the same honey brush on a blank canvas
// to isolate the change in glow from the new position of the crescent.
const edited = main
  .replace('MOON_X: i32 = 155', 'MOON_X: i32 = 203')
  .replace('GLOW: f32 = 1.0', 'GLOW: f32 = 1.5')
const remix = await exercise(edited, 203)
assert.equal(remix.ambient, original.ambient)
const linear = value => value / (1 - value) // Undo expose() before comparing radiance.
const halo = scene => linear(scene.lit) - linear(scene.ambient)
assert.ok(Math.abs(halo(remix) / halo(original) - 1.5) < 1e-5, 'GLOW scales the painted light')
console.log('Light Garden passed Remix edits, lighting, occlusion, painting, scenes, undo, reset and idle uploads')
