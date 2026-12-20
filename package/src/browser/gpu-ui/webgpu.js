// Browser counterpart of render/gpu.zig's single-pass pipeline.
export async function pipeline(code) {
  const adapter = await navigator.gpu?.requestAdapter()
  if (!adapter) return null
  const device = await adapter.requestDevice()
  const format = navigator.gpu.getPreferredCanvasFormat()
  // Translate vertices in the shader so a scrolled panel can start outside
  // the canvas. Keep local coordinates for fragment clipping and sampling.
  code = code
    .replace('viewport: vec4f,', 'viewport: vec4f, origin: vec2f, targetSize: vec2f,')
    .replace('let dev = css * u.viewport.z;', 'let dev = css * u.viewport.z + u.origin;')
    .replace('dev.x / u.viewport.x', 'dev.x / u.targetSize.x')
    .replace('dev.y / u.viewport.y', 'dev.y / u.targetSize.y')
    .replace('let dp = in.pos.xy;', 'let dp = in.pos.xy - u.origin;')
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

export function gpuCanvas(
  canvas,
  { device, format, pipeline },
  { retained = false } = {},
) {
  const context = canvas.getContext('webgpu')
  context.configure({
    device,
    format,
    alphaMode: 'premultiplied',
    usage: GPUTextureUsage.RENDER_ATTACHMENT | (retained ? GPUTextureUsage.COPY_DST : 0),
  })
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
    size: 32,
    usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST,
  })
  const group = (index, resources) =>
    device.createBindGroup({
      layout: pipeline.getBindGroupLayout(index),
      entries: resources.map((resource, binding) => ({ binding, resource })),
    })
  const images = group(1, [maps[3].createView()])
  let storage, bindings, backing
  const matchesCanvas = () =>
    backing?.width === canvas.width && backing.height === canvas.height
  return {
    upload(kind, x, y, w, h, bytes) {
      queue.writeTexture(
        { texture: maps[kind], origin: [x, y] },
        bytes,
        { bytesPerRow: w * (kind ? 4 : 1) },
        [w, h],
      )
    },
    clear() {
      if (!matchesCanvas()) return
      const encoder = device.createCommandEncoder()
      encoder.beginRenderPass({colorAttachments:[{
        view:backing.createView(),loadOp:'clear',storeOp:'store',clearValue:[0,0,0,0],
      }]}).end()
      queue.submit([encoder.finish()])
    },
    draw(bytes, scale, rect, clip = rect) {
      // Regions cover their entire viewport opaquely. Resize invalidates them all.
      if (retained && !matchesCanvas()) {
        backing?.destroy()
        backing = device.createTexture({
          size: [canvas.width, canvas.height],
          format,
          usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.COPY_SRC,
        })
      }
      const { width, height } = rect ?? canvas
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
        new Float32Array([width, height, scale, 0, rect?.x ?? 0, rect?.y ?? 0, canvas.width, canvas.height]),
      )
      queue.writeBuffer(storage, 0, bytes)
      const encoder = device.createCommandEncoder()
      const pass = encoder.beginRenderPass({
        colorAttachments: [
          {
            view: (backing ?? context.getCurrentTexture()).createView(),
            loadOp: backing && rect ? 'load' : 'clear',
            clearValue: [0, 0, 0, 0],
            storeOp: 'store',
          },
        ],
      })
      if (clip) pass.setScissorRect(clip.x, clip.y, clip.width, clip.height)
      pass.setPipeline(pipeline)
      pass.setBindGroup(0, bindings)
      pass.setBindGroup(1, images)
      pass.draw(4, bytes.length / 224)
      pass.end()
      queue.submit([encoder.finish()])
    },
    present() {
      if (!matchesCanvas()) return
      const encoder = device.createCommandEncoder()
      encoder.copyTextureToTexture(
        { texture: backing },
        { texture: context.getCurrentTexture() },
        [canvas.width, canvas.height],
      )
      queue.submit([encoder.finish()])
    },
    dispose() {
      backing?.destroy()
      context.unconfigure()
      uniform.destroy()
      storage?.destroy()
      maps.forEach((t) => t.destroy())
    },
  }
}
