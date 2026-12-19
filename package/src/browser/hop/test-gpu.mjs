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
const tex = device.createTexture({
  size: [400, 300],
  format,
  usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.COPY_SRC,
})
const createCanvas = () => gpuCanvas(
  {
    width: 400,
    height: 300,
    getContext: () => ({
      configure() {},
      unconfigure() {},
      getCurrentTexture() {
        return tex
      },
    }),
  },
  gpu,
)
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
async function render() {
  const n = ui.draw(400, 300, 1)
  c.draw(new Uint8Array(ui.memory.buffer, ui.data(), n), 1)
  const b = device.createBuffer({
    size: 1792 * 300,
    usage: GPUBufferUsage.COPY_DST | GPUBufferUsage.MAP_READ,
  })
  const enc = device.createCommandEncoder()
  enc.copyTextureToBuffer(
    { texture: tex },
    { buffer: b, bytesPerRow: 1792 },
    [400, 300],
  )
  device.queue.submit([enc.finish()])
  await b.mapAsync(GPUMapMode.READ)
  const img = new Uint8Array(b.getMappedRange())
  const raw = new Uint8Array(400 * 300 * 4)
  for (let y = 0; y < 300; y++)
    raw.set(img.subarray(y * 1792, y * 1792 + 1600), y * 1600)
  if (format === 'bgra8unorm')
    for (let i = 0; i < raw.length; i += 4) {
      const r = raw[i]
      raw[i] = raw[i + 2]
      raw[i + 2] = r
    }
  assert.ok(n > 0)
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
tex.destroy()
assert.equal(await device.popErrorScope(), null)
c.dispose()
device.destroy()
