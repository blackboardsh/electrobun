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
  // Image slots belong to one document. All regions in a shared window
  // use the same device and memory, but may have an image with id 1.
  const documents = new Map()
  function release(ui) {
    const cache = documents.get(ui)
    if (!cache) return
    for (const item of cache.values()) item.texture.destroy()
    documents.delete(ui)
  }
  let serial = 0
  function prepare(ui, count) {
    if (!count) { release(ui); return }
    const records = new Uint32Array(ui.memory.buffer, ui.imageDraws(), count * 6)
    const cache = documents.get(ui) ?? new Map()
    documents.set(ui, cache)
    const frame = ++serial
    for (let i = 0; i < records.length; i += 6) {
      const id = records[i+1], version = records[i+2]
      let item = cache.get(id)
      if (item?.version !== version) {
        const w = records[i+3], h = records[i+4], ptr = records[i+5]
        item?.texture.destroy()
        const tex = texture(w,h)
        item = { texture:tex, version, binding:group(1,[tex.createView()]) }
        cache.set(id,item)
        queue.writeTexture({texture:tex}, new Uint8Array(ui.memory.buffer,ptr,w*h*4),
          {bytesPerRow:w*4}, [w,h])
      }
      item.frame = frame
    }
    for (const [id,item] of cache) if (item.frame !== frame) {
      item.texture.destroy()
      cache.delete(id)
    }
    return {records,cache}
  }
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
    release,
    paint(ui, width, height, scale, rect, clip) {
      const n = ui.drawImages
        ? ui.drawImages(width,height,scale,device.limits.maxTextureDimension2D)
        : ui.draw(width,height,scale)
      if (!n) { release(ui); return false }
      const batch = prepare(ui, ui.imageCount?.() ?? 0)
      this.draw(new Uint8Array(ui.memory.buffer,ui.data(),n),scale,rect,clip,batch)
      return true
    },
    draw(bytes, scale, rect, clip = rect, batch) {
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
      // Split only around image primitives. Keep original instance offsets
      // so the same transform, clipping and blending code handles all draws.
      let first = 0
      function range(end, binding) {
        if (end <= first) return
        pass.setBindGroup(1,binding)
        pass.draw(4,end-first,0,first)
        first = end
      }
      if (batch) {
        const {records,cache} = batch
        for (let i = 0; i < records.length; i += 6) {
          range(records[i],images)
          range(records[i]+1,cache.get(records[i+1]).binding)
        }
      }
      range(bytes.length / 224,images)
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
      for (const ui of documents.keys()) release(ui)
      backing?.destroy()
      context.unconfigure()
      uniform.destroy()
      storage?.destroy()
      maps.forEach((t) => t.destroy())
    },
  }
}
