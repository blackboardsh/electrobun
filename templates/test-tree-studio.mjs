// Exercise actual uploads and transforms from both versions of the Spark guest.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from '../package/src/browser/hop/compiler.js'
import { launch } from '../package/src/browser/hop/guest.js'

const read = (root, files) => Object.fromEntries(files.map(file =>
  [file, readFileSync(new URL(root + file, import.meta.url), 'utf8')]))
const source = read('./spark-odin-tree-wgpu/', ['main.ts', 'artwork.ts'])
const sdk = read('../package/src/sdks/hop/', ['index.ts', 'thunder.ts', 'thumper.ts'])

for (const native of [false, true]) {
  const wasm = await compile(source, sdk, undefined, { native, optimize: true })
  const invoke = launch(await WebAssembly.compile(wasm))
  const assets = new Map()
  const ui = {}
  function run(name, args) {
    let frame
    for (const command of invoke(name, args)) {
      if (command.kind === 'signal') ui[command.name] = command.value
      if (command.kind !== 'frame') continue
      for (const id of command.value.releases ?? []) assets.delete(id)
      if (!command.value.draws) continue
      frame = command.value
      for (const asset of frame.updates) {
        if (asset.vertices || asset.pixels) assets.set(asset.id, asset)
        else assets.delete(asset.id)
      }
    }
    return frame
  }
  function step(ratio = 1.75, dx = 0, still = false) {
    const frame = run('frame', [1/30, ratio, dx, 0, +!!dx, 0, 0, 0, 700*ratio, 700, +still])
    assert.ok(frame.draws.length > 0 && frame.draws.length <= 64*48)
    return frame
  }
  function settle() {
    // The native interpreter splits startup and species changes over several ticks.
    const frame = step()
    if (!native) return frame
    for (let i=0; i<26; i++) step()
    return step()
  }
  function inspect({draws}) {
    const wood = [], leaves = []
    for (let i=0; i<draws.length; i+=48) {
      const mesh = assets.get(draws[i+44])
      assert.ok(mesh?.vertices && assets.get(draws[i+45])?.pixels)
      if (mesh.elements.length === 6) continue // sky, cast shadow and ground cover
      const v = mesh.vertices
      const layer = draws[i+35] ? leaves : wood
      layer.push(v)
      for (let j=0; j<v.length; j+=11) {
        const x = draws[i]*v[j] + draws[i+4]*v[j+1] + draws[i+12]
        const y = draws[i+5]*v[j+1] + draws[i+13]
        const z = draws[i+10]*v[j+2] + draws[i+14]
        assert.ok(Math.abs(x)<=1 && Math.abs(y)<=1 && z>0 && z<1,
          'Fit the tree into the viewport, including all leaf corners')
      }
    }
    assert.ok(wood.length >= 12 && leaves.length >= 12, 'Branch and foliage meshes')
    return { wood, leaves }
  }

  run('start')
  const initial = inspect(settle())
  const originalSeed = ui.seedLabel
  assert.equal(ui.treeName, 'Field oak')
  assert.equal(ui.seasonName, 'Summer')
  const atlas = [...assets.values()].find(a => a.width===512 && a.height===512)
  assert.ok(atlas.pixels.some((c,i) => (i&3)===3 && c>0 && c<255), 'Soft leaf edges')
  const idle = step()
  assert.equal(idle.updates.length, 0)
  assert.notDeepEqual(step().draws, idle.draws, 'The wind moves the branches without new uploads')
  const still = step(.5, 0, true)
  assert.deepEqual(step(.5, 0, true).draws, still.draws)
  inspect(step(.5, -600))
  assert.equal(ui.windLabel, '100% west')
  inspect(step(.5, 600))
  assert.equal(ui.windLabel, '100% east')

  run('season')
  const autumn = inspect(step())
  assert.equal(ui.seasonName, 'Autumn')
  assert.deepEqual(autumn.wood, initial.wood)
  assert.notDeepEqual(autumn.leaves, initial.leaves)
  run('season')
  assert.deepEqual(inspect(step()), initial, 'Summer colors return to the same leaves')

  run('grow')
  assert.ok(step().draws.length < idle.draws.length)
  for (let i=0; i<90; i++) assert.equal(step().updates.length, 0)
  assert.deepEqual(inspect(step()), initial)
  run('species')
  const birch = inspect(settle())
  assert.equal(ui.treeName, 'Birch')
  assert.notDeepEqual(birch.wood, initial.wood)
  inspect(step(.48, -600))
  run('species')
  assert.deepEqual(inspect(settle()), initial, 'The same species and seed reproduce the model')

  // Repeated regeneration used to exhaust the 16 MiB guest heap.
  for (let i=0; i<8; i++) {
    run('nextSeed')
    const tree = inspect(settle())
    assert.notDeepEqual(tree.wood, initial.wood)
    assert.notEqual(ui.seedLabel, originalSeed)
    assert.ok(assets.size < 64, 'Dispose of discarded models')
    inspect(step(.51, i%2 ? -600 : 600))
  }
  console.log('Tree Studio', native ? 'native' : 'browser', 'framing, controls and retained resources passed')
}
