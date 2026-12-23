// Browser counterpart of render/gpu.zig's primitive pipeline.
// Surface diagnostics must never reflect driver strings, device IDs or errors.
const reasons = new Set(['forced','webgpu-unavailable','adapter-unavailable','init-failed','frame-unsupported','device-lost'])
export function reportRenderer(root,renderer,reason) {
  const gpu = renderer === 'WebGPU'
  const backend = gpu ? 'WebGPU' : 'CPU'
  if (root.getAttribute('data-renderer') !== backend) root.setAttribute('data-renderer',backend)
  const previous = root.getAttribute('data-renderer-fallback')
  if (gpu) {
    if (previous != null) root.removeAttribute('data-renderer-fallback')
  } else {
    const fallback = reasons.has(reason) ? reason : 'unknown'
    if (previous !== fallback) root.setAttribute('data-renderer-fallback',fallback)
  }
}

export async function pipeline(code) {
  let adapter
  try { adapter = await navigator.gpu?.requestAdapter() }
  catch { return null }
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
    // Opacity layers live in the same translated canvas space as the output.
    .replace('let uv = dp / u.viewport.xy;', 'let uv = in.pos.xy / u.targetSize;')
  const module = device.createShaderModule({ code })
  const blend = { srcFactor: 'one', dstFactor: 'one-minus-src-alpha' }
  const backdrop = code.includes('fn fs_backdrop(') && device.createRenderPipelineAsync({
    layout: 'auto',
    vertex: { module, entryPoint: 'vs_fullscreen' },
    fragment: { module, entryPoint: 'fs_backdrop', targets: [{ format }] },
    primitive: { topology: 'triangle-list' },
  }).catch(() => null)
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
  return { device, format, pipeline, backdrop: await backdrop }
}

// Standalone canvases own their primitive buffer. Shared surfaces already
// retain a window-sized texture and supply their own rectangles. A swap
// texture is transient in both cases, so present the complete image to it.
const stride = 56 // 224-byte Prim in render/gpu.zig
function equal(a, b) {
  if (a === b) return true
  if (!a || !b || a.length !== b.length) return false
  for (let i = 0; i < a.length; ++i) if (a[i] !== b[i]) return false
  return true
}

// Transform the exact vertex quad used by vs_main. Old AND new bounds matter
// for motion. The padding covers rounding, clipping and layer sampling. Reject
// non-finite or extreme transforms whose f32 cancellation could exceed it.
function include(rects, p, i, scale, width, height) {
  const x = p[i], y = p[i+1], w = p[i+2], h = p[i+3]
  const a = p[i+32]*scale, b = p[i+33]*scale, c = p[i+34]*scale, d = p[i+35]*scale
  const tx = p[i+36]*scale, ty = p[i+37]*scale
  const limit = (Math.abs(x)+Math.abs(w))*(Math.abs(a)+Math.abs(b)) +
    (Math.abs(y)+Math.abs(h))*(Math.abs(c)+Math.abs(d)) + Math.abs(tx)+Math.abs(ty)
  if (!(limit < 1e6)) return false
  const u = a*x+c*y+tx, v = b*x+d*y+ty
  let l = Math.max(0, Math.floor(u+Math.min(0,a*w)+Math.min(0,c*h))-2)
  let t = Math.max(0, Math.floor(v+Math.min(0,b*w)+Math.min(0,d*h))-2)
  let r = Math.min(width, Math.ceil(u+Math.max(0,a*w)+Math.max(0,c*h))+2)
  let bottom = Math.min(height, Math.ceil(v+Math.max(0,b*w)+Math.max(0,d*h))+2)
  if (r <= l || bottom <= t) return true
  // Coalesce when the extra fragment cost is small relative to another
  // draw of every batch. Always merge overlaps to avoid double blending.
  for (let j = 0; j < rects.length;) {
    const q = rects[j]
    if (l >= q.l && t >= q.t && r <= q.r && bottom <= q.b) return true
    const left = Math.min(l,q.l), top = Math.min(t,q.t)
    const right = Math.max(r,q.r), end = Math.max(bottom,q.b)
    const area = (r-l)*(bottom-t) + (q.r-q.l)*(q.b-q.t)
    if ((l >= q.r || t >= q.b || r <= q.l || bottom <= q.t) &&
        (right-left)*(end-top) > area * 1.25 + 1024) {
      j++
      continue
    }
    l = left; t = top; r = right; bottom = end
    rects.splice(j,1)
    j = 0
  }
  if (rects.length >= 8) return false
  rects.push({l,t,r,b:bottom})
  return true
}

function damage(previous, bytes, scale, width, height) {
  const old = previous.words
  const next = new Uint32Array(bytes.buffer, bytes.byteOffset, bytes.byteLength / 4)
  const before = new Float32Array(old.buffer)
  const after = new Float32Array(next.buffer, next.byteOffset, next.length)
  const rects = [], writes = []
  for (let i = 0; i < next.length; i++) {
    if (old[i] === next[i]) continue
    const start = i - i % stride
    if (!include(rects,before,start,scale,width,height) ||
        !include(rects,after,start,scale,width,height)) return null
    const last = writes.at(-1)
    if (last && start <= last.end + stride) last.end = start + stride
    else if (writes.length < 16) writes.push({start,end:start+stride})
    else return null
    i = start + stride - 1
  }
  // Full redraw also avoids persisting a texture for repeatedly rewritten
  // views, where the retained image and extra copy have no benefit.
  const pixels = rects.reduce((sum,q) => sum + (q.r-q.l)*(q.b-q.t), 0)
  if (!pixels || pixels >= width*height/2) return null
  return {rects,writes,next}
}

export function gpuCanvas(
  canvas,
  { device, format, pipeline, backdrop },
  { retained = false } = {},
) {
  const sampled = backdrop ? GPUTextureUsage.TEXTURE_BINDING : 0
  const context = canvas.getContext('webgpu')
  context.configure({
    device,
    format,
    alphaMode: 'premultiplied',
    usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.COPY_DST | (retained ? 0 : sampled),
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
    null, // color glyphs share the dummy binding until the first RGBA upload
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
  // Reuse a texture across sibling opacity groups and across panels.
  const scratch = []
  let usedLayers = 0
  function releaseLayers(keep = 0) {
    while (scratch.length > keep) scratch.pop().texture.destroy()
    usedLayers = 0
  }
  function createLayer() {
    const texture = device.createTexture({
      size: [canvas.width, canvas.height],
      format,
      usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.TEXTURE_BINDING,
    })
    const view = texture.createView()
    return { texture, view, binding: group(1, [view]) }
  }
  // A blur uses one shared scratch texture, two small uniform buffers and
  // the normalized kernel recorded by the frame builder.
  const blurUniforms = []
  const params = new Float32Array(8 + 12 * 4)
  function blur(encoder, output, kernel, pairs, x, y, right, bottom) {
    if (x >= right || y >= bottom) return
    const { width, height } = canvas
    usedLayers = Math.max(usedLayers, 1)
    const tmp = (scratch[0] ??= createLayer()).view
    params.set([(x + .5) / width, (y + .5) / height, (right - .5) / width, (bottom - .5) / height])
    params[6] = kernel[0]
    params[7] = pairs
    for (let i = 0; i < pairs; i++) {
      params[8+i*4] = kernel[2+i*2]
      params[9+i*4] = kernel[3+i*2]
    }
    for (let axis = 0; axis < 2; axis++) {
      params[4] = axis ? 0 : 1 / width
      params[5] = axis ? 1 / height : 0
      const buffer = blurUniforms[axis] ??= device.createBuffer({
        size: params.byteLength, usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST,
      })
      queue.writeBuffer(buffer, 0, params)
      const pass = encoder.beginRenderPass({colorAttachments:[{
        view: axis ? output : tmp, clearValue: [0,0,0,0],
        loadOp: axis ? 'load' : 'clear', storeOp: 'store',
      }]})
      pass.setScissorRect(x, y, right - x, bottom - y)
      pass.setPipeline(backdrop)
      pass.setBindGroup(0, device.createBindGroup({
        layout: backdrop.getBindGroupLayout(0),
        entries: [
          { binding: 0, resource: { buffer } },
          { binding: 1, resource: axis ? tmp : output },
          { binding: 2, resource: sampler },
        ],
      }))
      pass.draw(3)
      pass.end()
    }
  }
  let storage, bindings, backing, previous, lut
  function forget() {
    previous = undefined
    if (!retained) {
      backing?.destroy()
      backing = undefined
    }
  }
  // Only retain a texture after seeing a sparse change. A static window
  // keeps no extra GPU surface. Do not grow without bound on large displays.
  function snapshot(ui, bytes, width, height, scale, records, layers, reuse) {
    if (bytes.length > 2*1024*1024 || width*height > 8*1024*1024) return
    // A backdrop samples neighboring pixels. An opacity group can still
    // redraw in its own scratch texture before its parent is scissored.
    if (layers) for (let i=1; i<layers.length; i+=2) if (layers[i] === 2) return
    if (reuse && previous?.ui === ui && previous.width === width && previous.height === height &&
        previous.scale === scale && previous.words.byteLength === bytes.length &&
        equal(previous.layers,layers) && equal(previous.records,records)) {
      const diff = damage(previous, bytes, scale, width, height)
      if (diff) {
        for (const {start,end} of diff.writes)
          previous.words.set(diff.next.subarray(start,end),start)
        return {snapshot:previous, diff}
      }
    }
    const words = new Uint32Array(bytes.buffer,bytes.byteOffset,bytes.length/4)
    const copy = previous?.words.length === words.length ? previous.words : new Uint32Array(words.length)
    copy.set(words)
    return {snapshot:{ui,width,height,scale,words:copy,records:records?.slice(),layers:layers?.slice()}}
  }
  const matchesCanvas = () =>
    backing?.width === canvas.width && backing.height === canvas.height
  return {
    upload(kind, x, y, w, h, bytes) {
      // The engine sends all gradient rows on every draw. Ignore an exact
      // repeat. Glyph changes and any different LUT invalidate old pixels.
      const completeLut = !retained && kind === 2 && x === 0 && y === 0 && w === 256 && h <= 512
      if (completeLut && equal(lut,bytes)) return
      if (kind === 2) lut = undefined
      previous = undefined
      if (kind === 1 && !maps[1]) {
        maps[1] = texture(1024, 1024)
        bindings = null
      }
      queue.writeTexture(
        { texture: maps[kind], origin: [x, y] },
        bytes,
        { bytesPerRow: w * (kind ? 4 : 1) },
        [w, h],
      )
      if (completeLut) lut = bytes.slice()
    },
    clear() {
      if (!retained) { forget(); return }
      if (!matchesCanvas()) return
      const encoder = device.createCommandEncoder()
      encoder.beginRenderPass({colorAttachments:[{
        view:backing.createView(),loadOp:'clear',storeOp:'store',clearValue:[0,0,0,0],
      }]}).end()
      queue.submit([encoder.finish()])
    },
    release,
    paint(ui, width, height, scale, rect, clip, reuse) {
      const limit = device.limits.maxTextureDimension2D
      // Cap simultaneous scratch allocations at 128 MiB.
      const depth = Math.min(8, Math.floor(128 * 1024 * 1024 / (4 * canvas.width * canvas.height)))
      const draw = (backdrop && ui.drawEffects) || ui.drawLayers
      // A shared window still has to redraw overlapping regions. Never
      // acquire a swap texture when keeping a standalone canvas intact.
      const full = !retained && !rect && !clip && reuse !== undefined && ui.drawFullCanvas
      const n = full ? full(width,height,scale,limit,depth,!!backdrop,reuse)
        : draw ? draw(width,height,scale,limit,depth)
        : (ui.drawImages ?? ui.draw)(width,height,scale,limit)
      if (full && n === -1) return true
      if (!n) {
        forget()
        releaseLayers()
        release(ui)
        return false
      }
      const batch = prepare(ui, ui.imageCount?.() ?? 0)
      const count = ui.layerCount?.() ?? 0
      const layers = count ? new Uint32Array(ui.memory.buffer,ui.layerCommands(),count*2) : undefined
      const bytes = new Uint8Array(ui.memory.buffer,ui.data(),n)
      // Full canvases always start with the document background. Use the
      // render pass clear for opaque backgrounds instead of shading it again.
      const bg = full && scale >= 1 && width === canvas.width && height === canvas.height
        ? new Float32Array(bytes.buffer,bytes.byteOffset + 48,4) : null
      const opaque = bg?.[3] === 1
      const plan = opaque && snapshot(ui,bytes,width,height,scale,batch?.records,layers,reuse)
      this.draw(bytes,scale,rect,clip,batch,layers,opaque ? bg : null,plan)
      previous = plan?.snapshot
      return true
    },
    draw(bytes, scale, rect, clip = rect, batch, layers, background, plan) {
      // Mark invalid before any potentially throwing GPU calls.
      previous = undefined
      if (!retained && !plan?.diff) forget()
      const partial = plan?.diff && matchesCanvas() ? plan.diff : null
      const tex = scratch[0]?.texture
      if (tex && (tex.width !== canvas.width || tex.height !== canvas.height)) releaseLayers()
      // Regions cover their entire viewport opaquely. Resize invalidates them all.
      if ((retained || plan?.diff) && !matchesCanvas()) {
        backing?.destroy()
        backing = device.createTexture({
          size: [canvas.width, canvas.height],
          format,
          usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.COPY_SRC | sampled,
        })
      }
      const { width, height } = rect ?? canvas
      if (!storage || storage.size < bytes.length) {
        storage?.destroy()
        storage = device.createBuffer({
          size: bytes.length,
          usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST,
        })
        bindings = null
      }
      if (!bindings) {
        bindings = group(0, [
          { buffer: uniform },
          { buffer: storage },
          ...maps.slice(0, 3).map((t) => (t ?? maps[3]).createView()),
          sampler,
        ])
      }
      queue.writeBuffer(
        uniform,
        0,
        new Float32Array([width, height, scale, 0, rect?.x ?? 0, rect?.y ?? 0, canvas.width, canvas.height]),
      )
      if (partial) {
        for (const {start,end} of partial.writes)
          queue.writeBuffer(storage,start*4,bytes.subarray(start*4,end*4))
      } else queue.writeBuffer(storage, 0, bytes)
      const encoder = device.createCommandEncoder()
      const output = (backing ?? context.getCurrentTexture()).createView()
      let depth = 0
      function begin(clear) {
        const pass = encoder.beginRenderPass({
          colorAttachments: [{
            view: depth ? scratch[depth-1].view : output,
            loadOp: clear ? 'clear' : 'load',
            clearValue: !depth && background ? background : [0, 0, 0, 0],
            storeOp: 'store',
          }],
        })
        if (clip) pass.setScissorRect(clip.x, clip.y, clip.width, clip.height)
        pass.setPipeline(pipeline)
        pass.setBindGroup(0, bindings)
        return pass
      }
      // On partial redraw each scissor starts with the opaque viewport
      // quad. A render-pass clear would erase the other retained pixels.
      let pass = begin(!(backing && rect) && !partial)
      let first = background && !partial ? 1 : 0
      function range(end, binding) {
        if (end <= first) return
        pass.setBindGroup(1,binding)
        if (partial && !depth) {
          for (const q of partial.rects) {
            pass.setScissorRect(q.l,q.t,q.r-q.l,q.b-q.t)
            pass.draw(4,end-first,0,first)
          }
        } else pass.draw(4,end-first,0,first)
        first = end
      }
      let i = 0
      function until(end) {
        // Only images sample group 1 in these spans. Keep fills, text and
        // repeated images together until the texture or render pass changes.
        let binding
        if (batch) {
          const {records,cache} = batch
          while (i < records.length && records[i] < end) {
            const next = cache.get(records[i+1]).binding
            if (binding && binding !== next) range(records[i],binding)
            binding = next
            i += 6
          }
        }
        range(end,binding ?? images)
      }
      // Finish each group before sampling it. Applying opacity per child
      // instead would leak covered colors through overlapping primitives.
      if (layers) for (let j = 0; j < layers.length; j += 2) {
        const at = layers[j]
        until(at)
        pass.end()
        if (layers[j+1] === 2) {
          const pairs = layers[j+7]
          const kernel = new Float32Array(layers.buffer,layers.byteOffset+4*(j+6),2+pairs*2)
          const x = rect?.x ?? 0, y = rect?.y ?? 0
          const pane = clip ?? {x:0,y:0,width:canvas.width,height:canvas.height}
          blur(encoder, output, kernel, pairs,
            Math.max(pane.x, x + layers[j+2]), Math.max(pane.y, y + layers[j+3]),
            Math.min(pane.x + pane.width, x + layers[j+4]), Math.min(pane.y + pane.height, y + layers[j+5]))
          j += 6 + pairs * 2
          pass = begin(false)
        } else if (layers[j+1]) {
          scratch[depth] ??= createLayer()
          depth++
          usedLayers = Math.max(usedLayers, depth)
          pass = begin(true)
        } else {
          const layer = scratch[--depth]
          pass = begin(false)
          range(at+1,layer.binding)
        }
      }
      until(bytes.length / 224)
      pass.end()
      if (!retained && backing) encoder.copyTextureToTexture(
        { texture:backing }, { texture:context.getCurrentTexture() }, [canvas.width,canvas.height])
      queue.submit([encoder.finish()])
      // Shared windows may draw more regions before presentation.
      if (!retained) releaseLayers(usedLayers)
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
      releaseLayers(usedLayers)
    },
    dispose() {
      previous = lut = undefined
      for (const ui of documents.keys()) release(ui)
      backing?.destroy()
      releaseLayers()
      context.unconfigure()
      for (const buffer of blurUniforms) buffer.destroy()
      uniform.destroy()
      storage?.destroy()
      maps.forEach((t) => t?.destroy())
    },
  }
}
