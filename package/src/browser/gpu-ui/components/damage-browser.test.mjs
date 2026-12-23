// Exercise the actual host canvas with the same browser fixtures as the
// input tests. Keep the legacy bounding box valid alongside the region list.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { createRequire } from 'node:module'
import { resolve } from 'node:path'
const require = createRequire(import.meta.url)
const { SPARK_BROWSER_OUT: dir, SPARK_ESBUILD } = process.env
const playwright = process.env.ELECTROBUN_TEST_PLAYWRIGHT || process.env.DASH_BROWSER_SMOKE_PLAYWRIGHT
for (const name of ['chromium','webkit']) test(name + ' presents independent CPU regions without stale pixels', async t => {
  if (!dir || !playwright) return t.skip('Requires Spark browser build and Playwright')
  const script = require(SPARK_ESBUILD || 'esbuild').buildSync({
    absWorkingDir:import.meta.dirname, entryPoints:['../../hop/runtime.js'], bundle:true,
    format:'iife', globalName:'Spark', write:false, define:{'import.meta.url':'self.location.href'},
  }).outputFiles[0].text
  const kit = name => readFileSync(resolve(dir,name)).toString('base64')
  const browser = await require(playwright)[name].launch()
  try {
    const page = await browser.newPage()
    await page.addScriptTag({content:script})
    const metrics = await page.evaluate(async ([binary,font]) => {
      const bytes = b => Uint8Array.from(atob(b), c => c.charCodeAt(0))
      const root = document.createElement('main')
      document.body.appendChild(root)
      const surface = Spark.createSurface({module:await WebAssembly.compile(bytes(binary)), font:bytes(font)},root)
      const {ui,copy} = surface
      const css = `
        body {margin:0;background:#102030}
        div {position:absolute; width:54px; height:24px;
          background-image:linear-gradient(90deg,red,blue);
          background-size:200% 100%;animation:sweep 1s linear forwards}
        .left {left:10px;top:20px} .right {left:410px;top:230px}
        @keyframes sweep {from{background-position:0% 0} to{background-position:100% 0}}`
      if (!ui.mount(...copy('<div class="left"></div><div class="right"></div>'),...copy(css))) throw Error('mount')
      const ctx = root.querySelectorAll('canvas')[1].getContext('2d')
      const blits=[]
      const put=ctx.putImageData.bind(ctx)
      ctx.putImageData=(image,x,y,l,t,w,h)=>{
        blits.push([x+l,y+t,w,h])
        put(image,x,y,l,t,w,h)
      }
      function render(t,w=500,h=300,scale=1) {
        blits.length=0
        ui.setFrameTime(t,0)
        if (surface.paint(w,h,scale)!=='CPU') throw Error('expected CPU')
        const dirty=Array.from(new Uint32Array(ui.memory.buffer,ui.frameDamage(),4))
        const p=ctx.getImageData(0,0,w,h).data
        return {dirty,rects:blits.slice(),p}
      }
      function verifyFull(frame,t,w,h,s) {
        surface.suspend()
        const full=render(t,w,h,s)
        if (frame.p.some((v,i)=>v!==full.p[i])) throw Error('partial presentation differs from fresh canvas')
      }
      const first=render(0)
      const next=render(0.4)
      if (!next.p.some((v,i)=>v!==first.p[i])) throw Error('animation did not move')
      verifyFull(next,0.4)
      const scaled=render(0.45,1000,600,2)
      const fine=render(0.6,1000,600,2)
      verifyFull(fine,0.6,1000,600,2)
      render(2)
      const idle=render(3)
      ctx.canvas.width=0
      const reset=render(4)
      verifyFull(reset,4)
      surface.dispose()
      return {first:first.rects, next:next.rects, union:next.dirty, scaled:scaled.rects, fine:fine.rects, idle:idle.rects, reset:reset.rects}
    },[kit('ui.wasm'),kit('Roboto-Subset.ttf')])
    assert.deepEqual(metrics.first,[[0,0,500,300]])
    assert.equal(metrics.next.length,2)
    assert.equal(metrics.fine.length,2)
    assert.ok(metrics.union[2]>400 && metrics.union[3]>200)
    assert.deepEqual(metrics.scaled,[[0,0,1000,600]])
    assert.deepEqual(metrics.idle,[])
    assert.deepEqual(metrics.reset,metrics.first)
  } finally { await browser.close() }
})
