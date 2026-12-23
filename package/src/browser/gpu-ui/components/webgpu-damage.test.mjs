// Optional pixel comparison on a real browser adapter. SwiftShader works on
// headless Chromium without a physical GPU or any external assets.
import assert from 'node:assert/strict'
import { createRequire } from 'node:module'
import { resolve } from 'node:path'
import { test } from 'node:test'

const kit = process.env.SPARK_BROWSER_OUT
const playwright = process.env.ELECTROBUN_TEST_PLAYWRIGHT || process.env.DASH_BROWSER_SMOKE_PLAYWRIGHT
test('scissored WebGPU frames match forced full draws byte for byte', { skip: !kit || !playwright }, async t => {
  const { chromium } = createRequire(import.meta.url)(playwright)
  const browser = await chromium.launch({args:[
    '--enable-unsafe-webgpu','--use-angle=swiftshader','--use-webgpu-adapter=swiftshader',
  ]})
  t.after(() => browser.close())
  const page = await browser.newPage({serviceWorkers:'block'})
  await page.route('**/*', route => {
    const {origin,pathname} = new URL(route.request().url())
    if (origin !== 'https://gpu.test') return route.abort()
    if (pathname === '/') return route.fulfill({contentType:'text/html',body:'<!doctype html>'})
    if (/^\/(webgpu|surface|system-glyphs)\.js$/.test(pathname))
      return route.fulfill({path:resolve(import.meta.dirname,'..',pathname.slice(1)),contentType:'text/javascript'})
    if (pathname === '/font.ttf') return route.fulfill({path:resolve(import.meta.dirname,'JetBrainsMono-Regular.ttf')})
    if (/^\/ui\.(wasm|wgsl)$/.test(pathname)) return route.fulfill({path:resolve(kit,pathname.slice(1))})
    return route.abort()
  })
  await page.goto('https://gpu.test/')
  const result = await page.evaluate(compareFrames, process.platform === 'linux' || process.env.ELECTROBUN_TEST_TEXTURE_TARGET === '1')
  assert.ok(result, 'Chromium requires a WebGPU adapter')
  assert.deepEqual(result.errors, [])
  assert.ok(result.partial >= 3, 'expected multiple independent partial redraws')
  assert.ok(result.sparse, 'expected a partial primitive upload')
})

async function compareFrames(textureTarget) {
  const { gpuCanvas, pipeline } = await import('/webgpu.js')
  const { surface } = await import('/surface.js')
  const graphics = await pipeline(await (await fetch('/ui.wgsl')).text())
  if (!graphics) return null
  const {device} = graphics
  const module = await WebAssembly.compile(await (await fetch('/ui.wasm')).arrayBuffer())
  const font = new Uint8Array(await (await fetch('/font.ttf')).arrayBuffer())
  const errors = []
  device.addEventListener('uncapturederror', e => errors.push(e.error.message))
  device.pushErrorScope('validation')
  const scissors = new Set()
  const set = GPURenderPassEncoder.prototype.setScissorRect
  GPURenderPassEncoder.prototype.setScissorRect = function(...args) {
    scissors.add(args.join(','))
    return set.apply(this,args)
  }
  let sparse = false, partial = 0
  const write = GPUQueue.prototype.writeBuffer
  GPUQueue.prototype.writeBuffer = function(buffer,offset,data,...rest) {
    if (offset && data.byteLength < buffer.size) sparse = true
    return write.call(this,buffer,offset,data,...rest)
  }
  // Linux headless Chromium can lose the GPU device importing a canvas
  // shared image. Exercise the same WebGPU pipeline against a fresh real
  // GPUTexture each frame, independent of the OS compositor.
  function textureCanvas() {
    let config, current
    const ctx = {
      configure(options) { config = options },
      getCurrentTexture() {
        return current ??= device.createTexture({
          size:[canvas.width,canvas.height],format:config.format,usage:config.usage,
        })
      },
      unconfigure() { current?.destroy(); current = undefined },
    }
    const canvas = {width:640,height:320,getContext:()=>ctx,discard:ctx.unconfigure}
    return canvas
  }
  function setup() {
    const canvas = textureTarget ? textureCanvas() : new OffscreenCanvas(640,320)
    const ctx = canvas.getContext('webgpu')
    const configure = ctx.configure.bind(ctx)
    ctx.configure = options => configure({...options,usage:options.usage | GPUTextureUsage.COPY_SRC})
    const target = gpuCanvas(canvas,graphics)
    const {ui,copy} = surface(module,font,()=>{},(...args)=>target.upload(...args))
    if (!ui.mount(...copy('<div id="a"></div><div id="b"></div><div id="group"><div id="child"></div></div>'),
        ...copy('body{margin:0;background:#293649}div{position:absolute;width:42px;height:26px;top:12px;left:11px;border-radius:7px;background:#52a3ca}#b{top:160px;left:340px;background:linear-gradient(110deg,#eff,#03b);background-size:240% 100%}#group{opacity:0.6;left:80px;top:60px}#child{background:#d46}')))
      throw Error('mount failed')
    function change(id,key,value) {
      ui.styleProperty(ui.findView(...copy('#'+id)),...copy(key),...copy(value))
    }
    async function render(reuse,scale) {
      if (!target.paint(ui,canvas.width,canvas.height,scale,undefined,undefined,reuse))
        throw Error('unexpected CPU fallback')
      // Queue a readback of the presented texture before yielding. The
      // cross-context drawImage path can return blank frames on Linux.
      const {width,height} = canvas
      const bytesPerRow = Math.ceil(width*4/256)*256
      const buffer = device.createBuffer({
        size:bytesPerRow*height, usage:GPUBufferUsage.COPY_DST | GPUBufferUsage.MAP_READ,
      })
      try {
        const encoder = device.createCommandEncoder()
        encoder.copyTextureToBuffer({texture:ctx.getCurrentTexture()},{buffer,bytesPerRow},[width,height])
        device.queue.submit([encoder.finish()])
        await buffer.mapAsync(GPUMapMode.READ)
        const data = new Uint8Array(buffer.getMappedRange())
        const pixels = new Uint8Array(width*height*4)
        for (let y=0;y<height;y++)
          pixels.set(data.subarray(y*bytesPerRow,y*bytesPerRow+width*4),y*width*4)
        return pixels
      } finally {
        buffer.destroy()
        canvas.discard?.()
      }
    }
    return {change,render,canvas,target}
  }
  const actual = setup(), reference = setup()
  let previous
  for (let i=0;i<12;i++) {
    for (const scene of [actual,reference]) {
      scene.change('a','left',(20+3*i)+'px')
      scene.change('b','background-position',(7*i)+'% 0')
      if (i===4) scene.change('child','background-color','#fff')
      if (i===6) scene.change('b','background','linear-gradient(110deg,#ff0,#3c1)')
      if (i===7) scene.canvas.width = 704
      if (i===10) scene.change('a','transform','rotate(18deg)')
    }
    const scale = i >= 8 ? 1.5 : 1
    scissors.clear()
    const a = await actual.render(i>0,scale)
    if (scissors.size >= 2) partial++
    const b = await reference.render(false,scale)
    if (a.some((v,j)=>v!==b[j])) throw Error('pixel mismatch at frame '+i)
    if (previous && !a.some((v,j)=>v!==previous[j])) throw Error('missing motion at frame '+i)
    previous = a
  }
  await device.queue.onSubmittedWorkDone()
  const validation = await device.popErrorScope()
  if (validation) errors.push(validation.message)
  actual.target.dispose()
  reference.target.dispose()
  return {errors,partial,sparse}
}
