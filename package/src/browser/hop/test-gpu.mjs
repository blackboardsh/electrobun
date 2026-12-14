import { create, globals } from 'webgpu'
import fs from 'node:fs'
import { strict as assert } from 'node:assert'
import { pipeline, gpuCanvas } from '../gpu-ui/webgpu.js'
Object.assign(globalThis, globals)
navigator.gpu = create([])
const root = new URL('../../', import.meta.url)
const read = (p) => fs.readFileSync(new URL(p, root))
const gpu = await pipeline(read('ui-core/src/render/ui.wgsl').toString())
if (!gpu) throw Error('No WebGPU adapter')
const { device, format } = gpu
console.log(format, device.adapterInfo)
device.pushErrorScope('validation')
const tex = device.createTexture({
  size: [400, 300],
  format,
  usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.COPY_SRC,
})
const c = gpuCanvas(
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
const { surface } = await import('../gpu-ui/surface.js')
const { ui, copy } = surface(
  await WebAssembly.compile(read('ui-core/zig-out/browser/ui.wasm')),
  read('ui-core/testdata/fonts/Roboto-Subset.ttf'),
  () => {},
  c.upload,
)
ui.number(...copy('count'), 42)
ui.mount(
  ...copy(read('sdks/hop/starter/view.html')),
  ...copy(read('sdks/hop/starter/style.css')),
)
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
const img = Buffer.from(b.getMappedRange()),
  raw = Buffer.concat(
    Array.from({ length: 300 }, (_, y) =>
      img.subarray(y * 1792, y * 1792 + 1600),
    ),
  )
if (format === 'bgra8unorm')
  for (let i = 0; i < raw.length; i += 4) {
    const r = raw[i]
    raw[i] = raw[i + 2]
    raw[i + 2] = r
  }
if (process.env.HOP_FRAME) fs.writeFileSync(process.env.HOP_FRAME, raw)
assert.ok(n > 0)
assert.ok(raw[0] > 230 && raw[1] > 230, 'Expected cream background')
assert.ok(
  raw.some((value, i) => i % 4 === 0 && value < 100),
  'Expected dark text',
)
b.unmap()
b.destroy()
tex.destroy()
assert.equal(await device.popErrorScope(), null)
console.log('Browser shader pipeline and GPU readback passed')
c.dispose()
device.destroy()
process.exit(0)
