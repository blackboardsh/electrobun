// Build ui-core/build-browser.sh first. Set MOBILE_PLAYWRIGHT to Playwright's package directory.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { build } from 'esbuild'

const engines = createRequire(import.meta.url)(process.env.MOBILE_PLAYWRIGHT || 'playwright')
const script = (await build({ entryPoints:['runtime.js'], bundle:true, format:'iife',
  globalName:'Spark', write:false, define:{'import.meta.url':'self.location.href'} })).outputFiles[0].text
const kit = name => readFileSync(new URL('../../ui-core/zig-out/browser/' + name, import.meta.url)).toString('base64')
for (const engine of ['chromium','webkit']) {
  const browser = await engines[engine].launch()
  try {
    const page = await browser.newPage()
    page.setDefaultTimeout(4000)
    await page.addScriptTag({content:script})
    await page.evaluate(async ([binary,font]) => {
      const bytes = b => Uint8Array.from(atob(b), c => c.charCodeAt(0))
      const root = document.createElement('div')
      root.style.cssText = 'position:relative;width:400px;height:500px'
      document.body.append(root)
      const module = await WebAssembly.compile(bytes(binary))
      const surface = Spark.createSurface({module,font:bytes(font)},root,id => window.actions.push(id))
      window.actions = []
      const {ui,copy} = surface
      ui.handler(...copy('act'), 42)
      ui.textValue(...copy('name'), ...copy('Continue'))
      if (!ui.mount(...copy(`<main><h1>Hello</h1><button onclick={act}>{name}</button>
        <input id="user" aria-label="Your name"><button disabled onclick={act}>Stop</button>
        <input type="checkbox" aria-label="Subscribe"><input type="password" id="secret">
        <div aria-hidden="true">Invisible</div></main>`), ...copy('input,button{display:block;box-sizing:border-box;height:40px;width:150px}')))
        throw Error('mount failed')
      ui.setField(...copy('secret'), ...copy('not-readable'))
      const paint = () => surface.paint(400,500,1)
      surface.enableAccessibility(paint, e => {throw e})
      paint()
      window.change = () => { ui.textValue(...copy('name'), ...copy('Done')); paint() }
      window.read = () => {
        const out = ui.alloc(40)
        const n = ui.fieldValue(...copy('user'), out, 40)
        return new TextDecoder().decode(new Uint8Array(ui.memory.buffer,out,n))
      }
      window.teardown = () => surface.dispose()
      window.testFade = () => {
        const panel = document.createElement('div')
        document.body.append(panel)
        let frames = 0
        const repaint = () => requestAnimationFrame(paintPanel)
        const view = Spark.createSurface({module,font:bytes(font)}, panel, undefined, repaint)
        const css = 'main{width:100px;height:100px;background:#008800;animation:enter .2s linear}@keyframes enter{from{opacity:0}}'
        if (!view.ui.mount(...view.copy('<main></main>'), ...view.copy(css))) throw Error('animation mount')
        function paintPanel() {
          ++frames
          view.paint(100,100,1)
        }
        paintPanel()
        window.frameState = () => {
          const canvas = panel.querySelector('canvas:not([hidden])')
          const [,green,,alpha] = canvas.getContext('2d').getImageData(50,50,1,1).data
          return {frames, green, alpha, delay:view.ui.nextFrameDelay()}
        }
      }
    }, [kit('ui.wasm'),kit('Roboto-Subset.ttf')])
    if (engine === 'chromium') {
      const client = await page.context().newCDPSession(page)
      const { nodes } = await client.send('Accessibility.getFullAXTree')
      assert.ok(nodes.some(n => !n.ignored && n.role?.value === 'button' && n.name?.value === 'Continue'))
      assert.ok(!JSON.stringify(nodes).includes('not-readable'))
    }
    assert.equal(await page.getByRole('heading',{name:'Hello'}).count(),1)
    assert.equal(await page.getByText('Invisible').count(),0)
    assert.equal(await page.locator('[type=password]').inputValue(),'')
    const button = page.getByRole('button',{name:'Continue'})
    assert.equal((await button.boundingBox()).width,150)
    await button.dispatchEvent('click')
    await page.getByRole('button',{name:'Stop'}).dispatchEvent('click')
    assert.deepEqual(await page.evaluate(() => actions),[42])
    await page.evaluate(() => change())
    assert.equal(await page.getByRole('button',{name:'Done'}).count(),1)
    const check = page.getByRole('checkbox',{name:'Subscribe'})
    await check.dispatchEvent('click')
    assert.equal(await check.getAttribute('aria-checked'),'true')
    const field = page.getByRole('textbox',{name:'Your name'})
    await field.fill('Ada')
    assert.equal(await page.evaluate(() => read()),'Ada')
    await page.evaluate(() => teardown())
    assert.equal(await page.getByRole('button').count(),0)
    await page.evaluate(() => testFade())
    await page.waitForFunction(() => frameState().delay === -1)
    const final = await page.evaluate(() => frameState())
    assert.ok(final.frames > 1 && final.green === 136 && final.alpha === 255, JSON.stringify(final))
    await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))))
    assert.equal((await page.evaluate(() => frameState())).frames,final.frames)
    console.log(engine,'GPU UI accessibility and animation clock passed')
  } finally { await browser.close() }
}
