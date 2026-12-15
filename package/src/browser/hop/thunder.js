const shader = `
struct Out { @builtin(position) pos:vec4f, @location(0) color:vec3f }
@vertex fn vs(@location(0) p:vec4f,@location(1) color:vec3f)->Out {
  return Out(p,color);
}
@fragment fn fs(in:Out)->@location(0) vec4f { return vec4f(in.color,1.); }
`

function gpuRenderer(canvas, { device, format }) {
  const ctx = canvas.getContext('webgpu')
  if (!ctx) throw Error('No WebGPU canvas')
  ctx.configure({ device, format, alphaMode: 'premultiplied' })
  const module = device.createShaderModule({ code: shader })
  const pipeline = device.createRenderPipeline({
    layout: 'auto',
    vertex: { module, entryPoint: 'vs', buffers: [{
      arrayStride: 28,
      attributes: [
        { shaderLocation: 0, format: 'float32x4', offset: 0 },
        { shaderLocation: 1, format: 'float32x3', offset: 16 },
      ],
    }] },
    depthStencil: { format: 'depth32float', depthWriteEnabled: true, depthCompare: 'less' },
    fragment: { module, entryPoint: 'fs', targets: [{ format }] },
  })
  let buffer, depth
  return {
    draw(data) {
      if (!buffer || buffer.size < data.byteLength) {
        buffer?.destroy()
        buffer = device.createBuffer({
          size: Math.max(1024, data.byteLength),
          usage: GPUBufferUsage.VERTEX | GPUBufferUsage.COPY_DST,
        })
      }
      if (depth?.width !== canvas.width || depth.height !== canvas.height) {
        depth?.destroy()
        depth = device.createTexture({ size: [canvas.width,canvas.height],
          format: 'depth32float', usage: GPUTextureUsage.RENDER_ATTACHMENT })
      }
      device.queue.writeBuffer(buffer, 0, data)
      const encoder = device.createCommandEncoder()
      const pass = encoder.beginRenderPass({
        colorAttachments: [{ view: ctx.getCurrentTexture().createView(),
          loadOp: 'clear', clearValue: [0,0,0,0], storeOp: 'store' }],
        depthStencilAttachment: { view: depth.createView(), depthLoadOp: 'clear',
          depthClearValue: 1, depthStoreOp: 'discard' },
      })
      pass.setPipeline(pipeline)
      pass.setVertexBuffer(0, buffer)
      pass.draw(data.length / 7)
      pass.end()
      device.queue.submit([encoder.finish()])
    },
    dispose() {
      buffer?.destroy()
      depth?.destroy()
      ctx.unconfigure()
    },
  }
}

// Approximate painter's order on devices without WebGPU.
function software(canvas) {
  const ctx = canvas.getContext('2d')
  return {
    draw(a) {
      ctx.clearRect(0, 0, canvas.width, canvas.height)
      const triangles = []
      for (let i = 0; i < a.length; i += 21) {
        let depth = 0
        for (let j = i; j < i+21; j += 7) {
          if (a[j+3] <= 0 || a[j+2] < 0 || a[j+2] > a[j+3]) { depth = -1; break }
          depth += a[j+2] / a[j+3]
        }
        if (depth >= 0) triangles.push({ i, depth })
      }
      for (const {i} of triangles.sort((l,r) => r.depth-l.depth)) {
        ctx.beginPath()
        for (let j = i; j < i+21; j += 7)
          ctx.lineTo((1+a[j]/a[j+3])*canvas.width/2, (1-a[j+1]/a[j+3])*canvas.height/2)
        ctx.closePath()
        ctx.fillStyle = ctx.strokeStyle = 'rgb(' + [4,5,6].map(k => Math.round(a[i+k]*255)).join(',') + ')'
        ctx.fill()
        ctx.stroke()
      }
    },
    dispose() {},
  }
}

export function thunder(host, graphics, tick) {
  let canvas = document.createElement('canvas'), renderer
  if (graphics) try {
    renderer = gpuRenderer(canvas, graphics)
  } catch (e) {
    console.warn(e)
    canvas = document.createElement('canvas')
  }
  host.dataset.renderer = renderer ? 'WebGPU' : 'Canvas 2D'
  if (!renderer) renderer = software(canvas)
  canvas.style.cssText = 'width:100%;height:100%;display:block'
  host.append(canvas)
  let frame, last = 0, dx = 0, dy = 0, drag
  host.style.touchAction = 'none'
  host.onpointerdown = e => {
    if (e.button !== 0 || drag) return
    host.setPointerCapture(e.pointerId)
    drag = e
  }
  host.onpointermove = e => {
    if (!drag || e.pointerId !== drag.pointerId) return
    dx += e.clientX - drag.clientX
    dy += e.clientY - drag.clientY
    drag = e
  }
  host.onpointerup = host.onlostpointercapture = host.onpointercancel = () => { drag = null }
  function animate(now) {
    frame = requestAnimationFrame(animate)
    const w = host.clientWidth, h = host.clientHeight
    if (!w || !h || host.closest('[inert]')) return
    const scale = Math.min(devicePixelRatio, 2, 2048 / Math.max(w,h))
    const width = Math.max(1,Math.round(w*scale)), height = Math.max(1,Math.round(h*scale))
    if (width !== canvas.width) canvas.width = width
    if (height !== canvas.height) canvas.height = height
    if (tick(Math.min(.05,(now-last)/1000), w/h, dx, dy, +!!drag)) {
      last = now
      dx = dy = 0
    }
  }
  if (tick) frame = requestAnimationFrame(animate)
  return {
    draw: renderer.draw,
    dispose() {
      cancelAnimationFrame(frame)
      renderer.dispose()
      host.onpointerdown = host.onpointermove = host.onpointerup =
        host.onpointercancel = host.onlostpointercapture = null
    },
  }
}
