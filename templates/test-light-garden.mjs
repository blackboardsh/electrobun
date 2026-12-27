// Validate the actual ink, shadow and mesh data submitted to Thunder.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from '../package/src/browser/hop/compiler.js'
import { launch } from '../package/src/browser/hop/guest.js'

const read = (root, files) => Object.fromEntries(files.map(file =>
  [file, readFileSync(new URL(root + file, import.meta.url), 'utf8')]))
const source = read('./spark-light-garden/', ['main.ts','artwork.ts'])
const sdk = read('../package/src/sdks/hop/', ['index.ts','thunder.ts','thumper.ts'])

for (const native of [false, true]) {
  const module = await WebAssembly.compile(await compile(source, sdk, undefined, { optimize:true, native }))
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
  console.log('Light Garden light, occlusion, painting, scene changes, undo, reset and idle uploads passed',native?'desktop':'browser')
}
