// Browser counterpart of render/gpu.zig's single-pass pipeline.
export async function pipeline(code) {
  const adapter = await navigator.gpu?.requestAdapter()
  if (!adapter) return null
  const device = await adapter.requestDevice()
  const format = navigator.gpu.getPreferredCanvasFormat()
  const module = device.createShaderModule({ code })
  const blend = { srcFactor: 'one', dstFactor: 'one-minus-src-alpha' }
  const pipeline = await device.createRenderPipelineAsync({
    layout: 'auto',
    vertex: { module, entryPoint: 'vs_main' },
    fragment: {
      module,
      entryPoint: 'fs_main',
      targets: [{ format, blend: { color: blend, alpha: blend } }],
    },
    primitive: { topology: 'triangle-strip' },
  })
  return { device, format, pipeline }
}

export function gpuCanvas(canvas, { device, format, pipeline }) {
  const context = canvas.getContext('webgpu')
  context.configure({ device, format, alphaMode: 'premultiplied' })
  const { queue } = device
  const texture = (width, height, format = 'rgba8unorm') =>
    device.createTexture({
      size: [width, height],
      format,
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST,
    })
  const maps = [
    texture(1024, 1024, 'r8unorm'),
    texture(1024, 1024),
    texture(256, 512),
    texture(1, 1),
  ]
  const sampler = device.createSampler({
    minFilter: 'linear',
    magFilter: 'linear',
  })
  const uniform = device.createBuffer({
    size: 16,
    usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST,
  })
  const group = (index, resources) =>
    device.createBindGroup({
      layout: pipeline.getBindGroupLayout(index),
      entries: resources.map((resource, binding) => ({ binding, resource })),
    })
  const images = group(1, [maps[3].createView()])
  let storage, bindings
  return {
    upload(kind, x, y, w, h, bytes) {
      queue.writeTexture(
        { texture: maps[kind], origin: [x, y] },
        bytes,
        { bytesPerRow: w * (kind ? 4 : 1) },
        [w, h],
      )
    },
    draw(bytes, scale) {
      if (!storage || storage.size < bytes.length) {
        storage?.destroy()
        storage = device.createBuffer({
          size: bytes.length,
          usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST,
        })
        bindings = group(0, [
          { buffer: uniform },
          { buffer: storage },
          ...maps.slice(0, 3).map((t) => t.createView()),
          sampler,
        ])
      }
      queue.writeBuffer(
        uniform,
        0,
        new Float32Array([canvas.width, canvas.height, scale, 0]),
      )
      queue.writeBuffer(storage, 0, bytes)
      const encoder = device.createCommandEncoder()
      const pass = encoder.beginRenderPass({
        colorAttachments: [
          {
            view: context.getCurrentTexture().createView(),
            loadOp: 'clear',
            clearValue: [0, 0, 0, 0],
            storeOp: 'store',
          },
        ],
      })
      pass.setPipeline(pipeline)
      pass.setBindGroup(0, bindings)
      pass.setBindGroup(1, images)
      pass.draw(4, bytes.length / 224)
      pass.end()
      queue.submit([encoder.finish()])
    },
    dispose() {
      context.unconfigure()
      uniform.destroy()
      storage?.destroy()
      maps.forEach((t) => t.destroy())
    },
  }
}
