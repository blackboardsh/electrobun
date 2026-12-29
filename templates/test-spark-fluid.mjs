// Run the Spark guest with the browser's actual retained-resource validation.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from '../package/src/browser/hop/compiler.js'
import { launch } from '../package/src/browser/hop/guest.js'

const read = path => readFileSync(new URL(path, import.meta.url), 'utf8')
const sdk = Object.fromEntries(['index.ts', 'thunder.ts'].map(file =>
  [file, read('../package/src/sdks/hop/' + file)]))
const source = read('./spark-odin-fluid-wgpu/main.ts')
const html = read('./spark-odin-fluid-wgpu/view.html')
const handlers = [...html.matchAll(/on(?:input|click)=\{(\w+)\}/g)].map(match => match[1])

for (const native of [false, true]) {
  const wasm = await compile(source, sdk, undefined, { native, optimize: native })
  const module = await WebAssembly.compile(wasm)
  const guest = launch(module)
  const state = {}
  let mesh
  function invoke(action, args, input) {
    const commands = guest(action, args, input)
    for (const command of commands) {
      if (command.kind === 'signal') state[command.name] = command.value
      if (command.kind !== 'frame' || command.value.releases) continue
      const { draws, updates } = command.value
      assert.equal(draws.length, 48)
      if (updates.length) {
        mesh = updates[0]
        assert.equal(mesh.vertices.length, 11 * state.width * state.height)
        assert.equal(mesh.elements.length, 6 * (state.width-1) * (state.height-1))
      }
      assert.equal(draws[44], mesh.id)
      return updates.length
    }
  }
  function tick(n, dt, aspect = 2) {
    for (let i = 0; i < n; i++) invoke('frame', [dt, aspect, 0, 0, 0])
  }
  function choose(level) {
    invoke('resolution', [], new Map([['resolution', new TextEncoder().encode(String(level))]]))
    tick(1, 1/60)
    assert.equal(state.level, level)
    assert.equal(state.automatic, 0)
  }
  function brightness(x, y) {
    const i = Math.round(y*(state.height-1))*state.width + Math.round(x*(state.width-1))
    return Math.max(...mesh.vertices.subarray(i*11+3, i*11+6))
  }

  invoke('start')
  for (const handler of handlers) {
    assert.ok(WebAssembly.Module.exports(module).some(e => e.name === handler))
    assert.ok(!(handler in state), 'labels and event handlers share a namespace')
  }
  const initial = state.level
  assert.equal(state.automatic, 1)
  assert.ok(state.width > 144 && state.height > 72)
  tick(1, 1/60)
  assert.ok(brightness(.1,.1) < .1)
  invoke('frame', [1/60, 2, 0, 0, 1, -.8, .8])
  assert.ok(brightness(.1,.1) > .6)
  invoke('pause')
  const pausedMesh = mesh
  tick(50, .05)
  assert.equal(state.level, initial)
  assert.equal(mesh, pausedMesh, 'paused frames reuse the geometry')
  choose(6)
  assert.ok(brightness(.1,.1) > .6, 'resize preserves a user-painted stroke')
  const high = state.width
  tick(1, 1/60, .5)
  assert.ok(state.height > state.width)
  assert.ok(brightness(.1,.1) > .6)
  choose(0)
  assert.ok(state.width < high/2)
  invoke('pause')
  tick(76, 1/60)
  assert.equal(state.level, 0, 'manual stays locked even with ample headroom')
  invoke('reset')
  assert.equal(state.automatic, 0)
  invoke('auto')
  assert.equal(state.automatic, 1)
  tick(40, 1/60)
  assert.equal(state.level, 0, 'one fast window is insufficient')
  tick(36, 1/60)
  assert.equal(state.level, 1, 'sustained headroom raises quality')
  tick(8, .5)
  tick(36, 1/24)
  assert.equal(state.level, 1, 'background gaps and 24 FPS are stable')
  tick(1, .05)
  tick(36, 1/30)
  assert.equal(state.level, 1, 'a single missed frame is insufficient')
  tick(32, 1/22)
  assert.equal(state.level, 0, 'sustained slow frames lower quality')
  tick(80, 1/60)
  assert.equal(state.level, 0, 'cooldown prevents oscillation')
  console.log('Neon Fluid Lab passed', native ? 'native' : 'browser', 'maximum 2:1 grid', high, high/2)
}
