import { pipeline, gpuCanvas } from '../gpu-ui/webgpu.js'
const assert = {
  ok(value, message) {
    if (!value) throw Error(message || 'GPU assertion failed')
  },
  equal(actual, expected) {
    if (actual !== expected) throw Error(actual?.message ?? String(actual))
  },
}
const root = new URL('../../', import.meta.url)
const read = async (p) => {
  const r = await fetch(new URL(p, root))
  if (!r.ok) throw Error('Missing ' + p)
  return new Uint8Array(await r.arrayBuffer())
}
const gpu = await pipeline(
  new TextDecoder().decode(await read('ui-core/src/render/ui.wgsl')),
)
if (!gpu) throw Error('No WebGPU adapter')
const { device, format } = gpu
console.log(format, device.adapterInfo)
device.pushErrorScope('validation')
const canvas = document.createElement('canvas')
canvas.width = 400
canvas.height = 300
const context = canvas.getContext('webgpu')
// Allow readback without changing production swapchain usage.
const configure = context.configure.bind(context)
context.configure = (options) => configure({
  ...options,
  usage: options.usage | GPUTextureUsage.COPY_SRC,
})
const createCanvas = () => gpuCanvas(canvas, gpu)
let c = createCanvas()
const { surface } = await import('../gpu-ui/surface.js')
const { ui, copy } = surface(
  await WebAssembly.compile(await read('ui-core/zig-out/browser/ui.wasm')),
  await read('ui-core/testdata/fonts/Roboto-Subset.ttf'),
  () => {},
  (...args) => c.upload(...args),
)
ui.number(...copy('count'), 42)
const theme = ui.number(...copy('dark'), 0)
ui.mount(
  ...copy(await read('sdks/hop/starter/view.html')),
  ...copy(await read('sdks/hop/starter/style.css')),
)
function draw(rect, clip) {
  const n = ui.draw(rect?.width ?? 400, rect?.height ?? 300, 1)
  assert.ok(n > 0)
  c.draw(new Uint8Array(ui.memory.buffer, ui.data(), n), 1, rect, clip)
}
async function render() {
  draw()
  return readback()
}
async function readback() {
  const { width, height } = canvas
  const row = width * 4
  const bytesPerRow = Math.ceil(row / 256) * 256
  const b = device.createBuffer({
    size: bytesPerRow * height,
    usage: GPUBufferUsage.COPY_DST | GPUBufferUsage.MAP_READ,
  })
  const enc = device.createCommandEncoder()
  enc.copyTextureToBuffer(
    { texture: context.getCurrentTexture() },
    { buffer: b, bytesPerRow },
    [width, height],
  )
  device.queue.submit([enc.finish()])
  await b.mapAsync(GPUMapMode.READ)
  const img = new Uint8Array(b.getMappedRange())
  const raw = new Uint8Array(row * height)
  for (let y = 0; y < height; y++)
    raw.set(img.subarray(y * bytesPerRow, y * bytesPerRow + row), y * row)
  if (format === 'bgra8unorm')
    for (let i = 0; i < raw.length; i += 4) {
      const r = raw[i]
      raw[i] = raw[i + 2]
      raw[i + 2] = r
    }
  b.unmap()
  b.destroy()
  return raw
}
const day = await render()
assert.ok(day[0] > 230 && day[1] > 230, 'Expected cream background')
assert.ok(
  day.some((value, i) => i % 4 === 0 && value < 100),
  'Expected dark text',
)
ui.set(theme, 1)
const night = await render()
assert.ok(
  night[0] < 60 && night[night.length - 4] < 60,
  'Expected dark background',
)
assert.ok(
  night.some((value, i) => i % 4 === 0 && value > 230),
  'Expected light text',
)
c.dispose()
ui.suspendRenderer()
c = createCanvas()
const resumed = await render()
assert.ok(resumed.every((pixel, i) => pixel === night[i]), 'Restored glyphs and theme should match every pixel')
c.dispose()
ui.suspendRenderer()
c = gpuCanvas(canvas, gpu, { retained: true })
const left = { x: 0, y: 0, width: 200, height: 300 }
const right = { ...left, x: 200 }
draw(left)
draw(right)
c.present()
const pair = await readback()
assert.ok(pair.every((v, i) => i % 1600 >= 800 || v === pair[i + 800]),
  'Translated surfaces should be identical')
assert.ok(pair[3] === 255 && pair[0] < 60 && pair.some((v, i) => i % 4 === 0 && v > 230),
  'Expected opaque dark panels with light text')

// A fresh swapchain texture must receive unchanged pixels too.
canvas.width = 400
ui.set(theme, 0)
draw({ x: 200, y: 100, width: 200, height: 200 })
c.present()
const updated = await readback()
const row = canvas.width * 4
const start = 100 * row + 200 * 4
assert.ok(updated.every((v, i) => (i >= start && i % row >= row / 2) || v === pair[i]),
  'Dirty region must preserve all other pixels')
assert.ok(updated[start] > 230 && updated.at(-4) > 230, 'Expected cream region')

// Move a panel above the canvas and expose only a slice of its body.
c.clear()
draw({...left,y:-60},{x:0,y:10,width:200,height:100})
c.present()
const clipped = await readback()
assert.ok(clipped[3] === 0 && clipped[row*10+3] === 255 && clipped[row*110+3] === 0,
  'A partially visible panel must stay inside its scrollport')
assert.ok(clipped.every((v,i)=>i%row<800 || v===0),'Old sibling pixels must be cleared')

// Recreate a smaller backing and ensure a full redraw covers it.
canvas.width = 200
draw(left)
c.present()
const resized = await readback()
assert.ok(resized[0] > 230 && resized.at(-4) > 230, 'Expected resized surface')
// The same image id and version in two documents must refer to separate
// textures. The canvas also contains an ordinary prim above each image.
function setPixel(r,g,b,a=255) {
  assert.ok(ui.setImage(...copy(new Uint8Array([120,r,g,b,a])),1,1,1))
}
function imagePanel(rect,r,g,b) {
  const handle = ui.newDocument()
  const panel = {}
  for (const fn of ['drawImages','imageCount','imageDraws','data'])
    panel[fn] = (...args)=>{ ui.useDocument(handle); return ui[fn](...args) }
  panel.memory = ui.memory
  setPixel(r,g,b)
  assert.ok(ui.mount(...copy('<img src="x"><div></div>'),
    ...copy('body{margin:0;background:#000}img{width:100px;height:100px}div{position:absolute;top:10px;left:10px;width:10px;height:10px;background:white}')))
  assert.equal(ui.draw(100,100,1),0) // legacy hosts still choose CPU
  return {
    paint() { assert.ok(c.paint(panel,100,100,1,rect,{...rect,height:70})) },
    dispose() { c.release(panel); ui.dropDocument(handle) },
  }
}
c.clear()
const red = imagePanel({x:0,y:0,width:100,height:100},255,0,0)
const green = imagePanel({x:100,y:0,width:100,height:100},0,255,0)
red.paint()
green.paint()
c.present()
const pixel = (data,x,y) => data.slice((y*canvas.width+x)*4,(y*canvas.width+x+1)*4).join(',')
const colors = await readback()
assert.equal(pixel(colors,40,40),'255,0,0,255')
assert.equal(pixel(colors,140,40),'0,255,0,255')
assert.equal(pixel(colors,15,15),'255,255,255,255')
assert.equal(pixel(colors,140,90),'0,0,0,0')
setPixel(0,0,255,128)
green.paint()
c.present()
const replaced = await readback()
assert.equal(pixel(replaced,140,40),'0,0,128,255')
assert.equal(pixel(replaced,40,40),'255,0,0,255')
ui.removeImage(...copy('x'))
green.paint()
c.present()
assert.equal(pixel(await readback(),140,40),'0,0,0,255')
red.dispose()
green.dispose()
// The same texture can be smooth and nearest in one pass. Exercise both
// the WebGPU renderer and the browser's WASM fallback.
const sampling = ui.newDocument()
assert.ok(ui.setImage(...copy(new Uint8Array([120,255,0,0,255,0,0,255,255])),1,2,1))
assert.ok(ui.mount(...copy('<img src="x"><img class="sharp" src="x">'),
  ...copy('body{margin:0}img{display:block;width:80px;height:20px}.sharp{image-rendering:pixelated}')))
const frame = ui.frame(100,50,1)
assert.ok(frame)
const software = new Uint8Array(ui.memory.buffer,frame,100*50*4)
assert.equal(software[(30*100+39)*4],255)
assert.equal(software[(30*100+40)*4],0)
assert.ok(software[(10*100+39)*4]>0 && software[(10*100+39)*4]<255)
assert.ok(c.paint(ui,100,50,1,{x:75,y:160,width:100,height:50}))
c.present()
const samplingPixels = await readback()
assert.equal(pixel(samplingPixels,114,190),'255,0,0,255')
assert.equal(pixel(samplingPixels,115,190),'0,0,255,255')
const smoothRed = samplingPixels[(170*canvas.width+114)*4]
assert.ok(smoothRed>0 && smoothRed<255)
c.release(ui)
ui.dropDocument(sampling)
// Overlap, nested and sibling opacity groups in a translated scrollport.
// An opaque image in the group must completely cover the red behind it.
const handle = ui.newDocument()
setPixel(0,255,0)
assert.ok(ui.mount(
  ...copy('<div><img src="x"><span></span></div><section></section>'),
  ...copy(`body{margin:0;background:#000}
    div{opacity:0.5;background:red;width:70px;height:70px}
    img,span,section{position:absolute;top:10px;width:20px;height:20px}
    img{left:10px}
    span{left:40px;opacity:0.5;background:blue}
    section{left:75px;opacity:0.5;background:white}`)))
assert.equal(ui.drawImages(100,100,1,1024),0)
assert.equal(ui.drawLayers(100,100,1,1024,1),0)
const box = {x:80,y:100,width:100,height:100}
assert.ok(c.paint(ui,100,100,1,box,{...box,height:50}))
c.present()
const grouped = await readback()
assert.equal(pixel(grouped,85,105),'128,0,0,255')
assert.equal(pixel(grouped,95,115),'0,128,0,255')
assert.equal(pixel(grouped,125,115),'64,0,64,255')
assert.equal(pixel(grouped,160,115),'128,128,128,255')
assert.equal(pixel(grouped,85,155),'0,0,0,0')
assert.equal(pixel(grouped,40,40),'255,0,0,255')
// Resize invalidates the backing and all scratch textures. Exercise a
// non-unit scale and verify that unsupported effects still request CPU.
canvas.width = 300
assert.ok(c.paint(ui,200,200,2,{x:100,y:0,width:200,height:200}))
c.present()
assert.equal(pixel(await readback(),130,30),'0,128,0,255')
c.release(ui)
ui.dropDocument(handle)
for (const effect of ['filter','backdrop-filter']) {
  const doc = ui.newDocument()
  assert.ok(ui.mount(...copy('<div></div>'),
    ...copy(`div{width:40px;height:40px;background:red;${effect}:blur(3px)}`)))
  assert.equal(c.paint(ui,100,100,1),false)
  ui.dropDocument(doc)
}
assert.equal(await device.popErrorScope(), null)
c.dispose()
device.destroy()
