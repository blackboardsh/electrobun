// Run from the repo with node templates/test-radiance.mjs.
// Test the actual AssemblyScript solver without a window or a GPU.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from '../package/src/browser/hop/compiler.js'

const source = {
  'main.ts': `
    export { SIZE, clearScene, setCell, beginSolve, stepSolve, red, green, blue } from "./artwork"
  `,
  'artwork.ts': readFileSync(new URL('./spark-light-garden/artwork.ts', import.meta.url), 'utf8'),
}

async function test(native) {
  const bytes = await compile(source, {}, undefined, { native, optimize: native })
  const { instance } = await WebAssembly.instantiate(bytes, {
    env: { abort: (_, __, line, column) => assert.fail(`AssemblyScript abort at ${line}:${column}`) },
  })
  const { SIZE, memory, clearScene, setCell, beginSolve, stepSolve, red, green, blue } = instance.exports
  const n = SIZE.value
  assert.equal(n, 64)
  const initialBytes = memory.buffer.byteLength
  // Leave at least 12 MiB of Spark's 16 MiB limit for the presentation layer.
  assert.ok(initialBytes <= 4 * 1024 * 1024)
  const steps = native ? 8 : 2
  function solve(editAfterFirstStep) {
    beginSolve()
    for (let i = 1; i <= steps; i++) {
      assert.equal(Boolean(stepSolve()), i === steps, `unexpected completion at tick ${i}`)
      if (i === 1) editAfterFirstStep?.()
    }
    assert.ok(stepSolve(), 'a completed solver should stay idle')
    assert.equal(memory.buffer.byteLength, initialBytes)
  }
  function image() {
    const pixels = new Float32Array(3 * n * n)
    let i = 0
    for (let y = 0; y < n; y++) {
      for (let x = 0; x < n; x++) {
        pixels[i++] = red(x, y)
        pixels[i++] = green(x, y)
        pixels[i++] = blue(x, y)
      }
    }
    assert.ok(pixels.every((v) => Number.isFinite(v) && v >= 0))
    return pixels
  }

  // Compare against an independent point-source integral in two dimensions.
  // The unit light subtends 1/r radians. For the slit, intersect the straight
  // source-to-receiver segment with an opening spanning eleven cell widths.
  function referenceError(slit) {
    clearScene()
    setCell(11, 29, 1, 0, 0, 1)
    if (slit) {
      for (let y = 0; y < n; y++) if (Math.abs(y - 29) > 5) setCell(32, y, 0, 0, 0, 1)
    }
    solve()
    let error = 0
    let total = 0
    for (let x = slit ? 33 : 0; x < n; x++) {
      for (let y = 0; y < n; y++) {
        const distance = Math.hypot(x - 11, y - 29)
        if (!distance) continue
        const visible = !slit || Math.abs(((y - 29) * (32 - 11)) / (x - 11)) <= 5.5
        const expected = visible ? 1 / (2 * Math.PI * distance) : 0
        error += Math.abs(red(x, y) - expected)
        total += expected
      }
    }
    return error / total
  }
  const free = referenceError(false)
  assert.ok(free < 0.05, `open-field relative L1 error ${free}`)
  const slit = referenceError(true)
  assert.ok(slit < 0.1, `relative L1 error behind aperture ${slit}`)
  assert.ok(red(47, 29) > 0.004 && red(47, 8) === 0)

  // Reversing endpoints must preserve the kernel, even with nonuniform
  // transmission, different slope signs and different major axes.
  function exchange(a, b) {
    clearScene()
    for (let i = 0; i < n; i++) {
      setCell(32, i, 0, 0, 0, (i % 7) / 9)
      setCell(i, 27, 0, 0, 0, (i % 13) / 15)
    }
    setCell(...a, 1, 0, 0, 1)
    setCell(...b, 0, 0, 0, 1)
    solve()
    return red(...b)
  }
  for (const [a, b] of [
    [[9, 11], [52, 39]],
    [[24, 49], [41, 5]],
    [[12, 20], [45, 53]],
    [[2, 3], [60, 59]],
  ]) {
    const ab = exchange(a, b)
    const ba = exchange(b, a)
    assert.ok(ab > 0 && Math.abs(ab - ba) < 1e-6 * ab, `asymmetric transfer ${ab} vs ${ba}`)
  }

  // Place each emitter one cell from a boundary. A periodic shortcut would
  // illuminate receivers on the far side of these full-width walls.
  for (const vertical of [false, true]) {
    const point = (x, y) => (vertical ? [x, y] : [y, x])
    clearScene()
    setCell(...point(1, 23), 1, 0, 0, 1)
    solve()
    const open = red(...point(62, 23))
    assert.ok(open > 0)
    for (let i = 0; i < n; i++) setCell(...point(32, i), 0, 0, 0, 0.75)
    solve()
    assert.ok(Math.abs(red(...point(62, 23)) / open - 0.25) < 1e-6)
    for (let i = 0; i < n; i++) setCell(...point(32, i), 0, 0, 0, 1)
    solve()
    for (let x = 33; x < n; x++) {
      for (let y = 0; y < n; y++) assert.equal(red(...point(x, y)), 0, 'wall or boundary leak')
    }
  }

  // With fixed opacity every channel is linear in the emitted light.
  // Clearing the brush canvas halfway through must affect only the next solve.
  clearScene()
  for (let y = 0; y < n; y++) {
    for (let x = 0; x < n; x++) {
      const r = ((x + 3 * y) % 13) / 12
      const g = ((y + 7 * x) % 17) / 16
      setCell(x, y, r, g, 0.25 * r + 0.75 * g, ((x * y) % 19) / 18)
    }
  }
  solve()
  const baseline = image()
  for (let i = 0; i < baseline.length; i += 3) {
    const expected = 0.25 * baseline[i] + 0.75 * baseline[i + 1]
    assert.ok(Math.abs(baseline[i + 2] - expected) < 2e-6 * expected)
  }
  solve(clearScene)
  assert.deepEqual(image(), baseline)
  solve()
  assert.ok(image().every((v) => v === 0))
  console.log({ native, steps, initialBytes, free, slit })
  return baseline
}

assert.deepEqual(await test(false), await test(true), 'browser and native builds disagree')
