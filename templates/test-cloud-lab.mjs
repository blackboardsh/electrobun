// Run with CLOUD_LAB pointing at a checkout of lovisdotio/cloud-lab ca81df11.
// PLAYWRIGHT_MODULE can point at Dash's installed playwright/index.mjs.
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import assert from 'node:assert/strict'
import { compile } from '../package/src/browser/hop/compiler.js'
import { launch } from '../package/src/browser/hop/guest.js'

const { chromium } = await import(process.env.PLAYWRIGHT_MODULE || 'playwright')
const root = process.env.CLOUD_LAB
if (!root) throw Error('Set CLOUD_LAB to the reference checkout')
const files = (prefix, names) =>
  Object.fromEntries(
    names.map((n) => [n, readFileSync(resolve(import.meta.dirname, prefix, n), 'utf8')]),
  )
const sdk = files('../package/src/sdks/hop', ['index.ts', 'thunder.ts'])
const code = files('spark-clouds', ['main.ts', 'artwork.ts', 'shaders.ts'])
const invoke = launch(new WebAssembly.Module(await compile(code, sdk)))
invoke('start')
const browser = await chromium.launch({ headless: !process.env.HEADED })
try {
  const page = await browser.newPage()
  await page.route('**/*', (route) => {
    const path = new URL(route.request().url()).pathname
    if (path === '/')
      return route.fulfill({ contentType: 'text/html', body: '<canvas></canvas><canvas></canvas>' })
    if (path === '/passes.js')
      return route.fulfill({
        contentType: 'text/javascript',
        body: files('../package/src/browser/hop', ['passes.js'])['passes.js'],
      })
    if (!/^\/(engine|examples)\/[\w-]+\.(mjs|dat|glsl)$/.test(path)) return route.abort()
    return route.fulfill({
      path: resolve(root, '.' + path),
      contentType: path.endsWith('.mjs') ? 'text/javascript' : 'application/octet-stream',
    })
  })
  await page.goto('http://localhost/')
  const w = 480,
    h = 270
  await page.evaluate(
    async ([w, h]) => {
      const { createCloudRenderer, clouds, lighting, scene } = await import('/engine/index.mjs')
      const { Camera } = await import('/examples/camera.mjs')
      const { recipe } = await import('/examples/experiences.mjs')
      const { fullscreen } = await import('/passes.js')
      const [a, b] = document.querySelectorAll('canvas')
      a.width = b.width = w
      a.height = b.height = h
      const lab = await createCloudRenderer(a),
        renderer = fullscreen(b)
      const rig = new Camera('cumulus', w / h)
      rig.setMode('fly', 'passage')
      window.compare = (
        passes,
        time,
        quality,
        index = -1,
        fly = false,
        tour = null,
        diagnostic = 0,
      ) => {
        for (const op of passes)
          if ((op.op === 1 || op.op === 7) && op.data)
            op.data = Uint8Array.from(atob(op.data), (c) => c.charCodeAt(0))
        if (time === null) {
          renderer.draw({ passes })
          return
        }
        let options = recipe('passage')
        if (tour) {
          options = recipe(tour)
          rig.reset(options.cloud)
          rig.setMode('fly', tour)
          rig.seek(5 * options.pace)
        } else if (index >= 0) {
          const cloud = Object.keys(clouds)[index]
          options = scene({
            ...options,
            cloud,
            lighting: Object.keys(lighting)[index % 7],
            ...lighting[Object.keys(lighting)[index % 7]],
          })
          rig.reset(cloud)
          if (fly) {
            rig.setMode('fly')
            rig.seek(9)
          }
        } else rig.seek(time)
        options.pass = diagnostic
        options.slice = diagnostic === 1 ? 0.5 : diagnostic === 6 ? 0.435 : diagnostic === 2 ? 0.43 : 0
        lab.draw(options, rig.view, time, { quality, accumulate: false })
        renderer.draw({ passes })
        const read = (canvas) => {
          const gl = canvas.getContext('webgl2'),
            data = new Uint8Array(w * h * 4)
          gl.readPixels(0, 0, w, h, gl.RGBA, gl.UNSIGNED_BYTE, data)
          if (gl.getError()) throw Error('GL error')
          return data
        }
        const x = read(a),
          y = read(b)
        if (!x.some((c, i) => i % 4 !== 3 && c)) throw Error('Blank reference')
        let error = 0,
          different = 0
        for (let i = 0; i < x.length; i++) {
          error += Math.abs(x[i] - y[i])
          if (x[i] !== y[i]) different++
        }
        return { time, quality, different, mean: error / (w * h * 3) }
      }
    },
    [w, h],
  )
  const tick = (dt, press = 0) =>
    invoke('frame', [dt, w / h, 0, 0, press, -0.8, -0.7, 0, w, h]).find((c) => c.kind === 'frame')
      ?.value.passes
  for (let i = 0; i < 7; i++) tick(0)
  async function compare(passes, time, ...params) {
    for (const op of passes)
      if (op.data instanceof Uint8Array) op.data = Buffer.from(op.data).toString('base64')
    const result = await page.evaluate((args) => window.compare(...args), [passes, time, ...params])
    if (time !== null) {
      console.log({ params, ...result })
      assert.equal(result.different, 0)
    }
  }
  let last = 0
  for (const [t, quality] of [
    [0, 0],
    [6, 0],
    [12, 0],
    [30, 0],
    [48, 0],
    [48, 2],
  ]) {
    if (quality) invoke('toggle')
    await compare(tick(t - last), t, quality)
    last = t
  }
  for (let i = 0; i < 8; i++) {
    invoke('cloud' + i)
    invoke('lamp' + (i % 7))
    await compare(tick(0), i ? 9 : 48, 2, i, false)
    invoke('fly')
    tick(0)
    tick(9)
    invoke('toggle')
    await compare(tick(0), 9, 2, i, true)
  }
  const tours = {
    gate: 'passage',
    updraft: 'thermal',
    vortex: 'vortex',
    tide: 'tide',
    wave: 'wave',
    vault: 'vault',
  }
  for (const [fn, tour] of Object.entries(tours)) {
    invoke(fn)
    // Process the new volume uploads before sampling a later frame.
    await compare(tick(0), null)
    tick(5)
    invoke('toggle')
    await compare(tick(0), tour === 'tide' ? 7 : 5, 2, -1, false, tour)
  }
  for (const [pass, fn] of [
    'composite',
    'distanceField',
    'erosionPass',
    'shadows',
    'scatteringPass',
    'ellipsoids',
    'voxels',
  ].entries()) {
    invoke(fn)
    await compare(tick(0), 5, 2, -1, false, 'vault', pass)
  }
} finally {
  await browser.close()
}
