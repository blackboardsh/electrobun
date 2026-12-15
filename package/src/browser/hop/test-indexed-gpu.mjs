// On localhost, import this module from a page with WebGPU support.
// Accept the test-indexed.mjs guest so the native and browser probes share
// vertex, transform, lighting and texture bytes.
import { launch } from './guest.js'
import { indexedGPU } from './indexed-renderer.js'

export async function verifyIndexedGPU(wasm) {
  const adapter = await navigator.gpu.requestAdapter()
  if (!adapter) throw Error('No WebGPU adapter')
  const device = await adapter.requestDevice()
  device.pushErrorScope('validation')
  const format = 'rgba8unorm'
  const color = device.createTexture({
    size:[64,64],format,usage:GPUTextureUsage.RENDER_ATTACHMENT|GPUTextureUsage.COPY_SRC,
  })
  const depth = device.createTexture({
    size:[64,64],format:'depth32float',usage:GPUTextureUsage.RENDER_ATTACHMENT,
  })
  const run = launch(await WebAssembly.compile(wasm))
  run('start')
  const renderer = indexedGPU(device, format)
  const output = device.createBuffer({ size:16384, usage:GPUBufferUsage.MAP_READ|GPUBufferUsage.COPY_DST })
  async function draw(frame) {
    const encoder = device.createCommandEncoder()
    const pass = encoder.beginRenderPass({
      colorAttachments:[{ view: color.createView(), loadOp:'clear', storeOp:'store', clearValue:[0,0,0,1] }],
      depthStencilAttachment:{ view:depth.createView(), depthLoadOp:'clear', depthClearValue:1, depthStoreOp:'discard' },
    })
    renderer.draw(pass, frame)
    pass.end()
    encoder.copyTextureToBuffer({ texture:color },{ buffer:output, bytesPerRow:256 },[64,64])
    device.queue.submit([encoder.finish()])
    await output.mapAsync(GPUMapMode.READ)
    const pixels = new Uint8Array(output.getMappedRange()).slice()
    output.unmap()
    const error = await device.popErrorScope()
    if (error) throw Error(error.message)
    device.pushErrorScope('validation')
    return (x,y,r,g,b) => {
      const i = (64*y+x)*4
      if (![r,g,b].every((v,k) => Math.abs(v-pixels[i+k]) <= 1))
        throw Error('Unexpected pixel at ' + x + ',' + y + ' = ' + pixels.slice(i,i+4).join(','))
    }
  }
  try {
    const first = run('frame',[.01,1,0,0,0])[0].value
    const pixel = await draw(first)
    pixel(16,16,255,0,0)
    pixel(48,16,0,128,0)
    pixel(16,48,0,0,255)
    pixel(48,48,255,128,255)
    const d = run('frame',[.01,1,0,0,0])[0].value.draws
    d[0] = .5
    d[12] = -.5
    const draws = new Float32Array(3*48)
    draws.set(d)
    d[12] = .5
    draws.set(d,48)
    d[12] = -.5
    d[14] = -.2
    d[31] = .5
    d[35] = 1
    d[45] = 0
    draws.set(d,96)
    const pair = await draw({draws,updates:[]})
    pair(8,16,255,64,128)
    pair(40,16,255,0,0)
    pair(56,48,255,128,255)
    return 'Indexed WebGPU texture, light, instances and transparent pass passed'
  } finally {
    renderer.dispose()
    output.destroy()
    color.destroy()
    depth.destroy()
    device.destroy()
  }
}
