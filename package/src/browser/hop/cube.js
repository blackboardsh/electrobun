// One little indexed mesh, shared by the browser GPU and software paths.
const faces = [
  [0, 1, 3, 2],
  [4, 5, 7, 6],
  [0, 2, 6, 4],
  [1, 3, 7, 5],
  [0, 1, 5, 4],
  [2, 3, 7, 6],
]
const colors = [
  '#8871ff',
  '#ac8aff',
  '#37cdb9',
  '#52ebcd',
  '#ff966c',
  '#ffca7e',
]
export function mesh(pitch, yaw, w, h) {
  const cy = Math.cos(yaw),
    sy = Math.sin(yaw),
    cx = Math.cos(pitch),
    sx = Math.sin(pitch)
  const vertices = Array.from({ length: 8 }, (_, i) => {
    const x = i & 1 ? 1 : -1,
      y = i & 2 ? 1 : -1,
      z = i & 4 ? 1 : -1
    const a = x * cy + z * sy,
      b = z * cy - x * sy,
      depth = b * cx + y * sx
    const s = (0.26 * Math.min(w, h) * 6) / (6 - depth)
    return [w / 2 + a * s, h / 2 + (y * cx - b * sx) * s, depth]
  })
  return faces
    .map((ids, i) => {
      const points = ids.map((j) => vertices[j])
      return {
        points,
        color: colors[i],
        z: points.reduce((n, p) => n + p[2], 0),
      }
    })
    .sort((a, b) => a.z - b.z)
}
const shader = `
struct Out {
 @builtin(position) position: vec4f,
 @location(0) color: vec3f,
 @location(1) uv: vec2f,
}
@vertex fn vs(@location(0) p:vec2f,@location(1) color:vec3f,@location(2) uv:vec2f)->Out {
 return Out(vec4f(p,0,1),color,uv);
}
@fragment fn fs(in:Out)->@location(0) vec4f {
 let d=min(in.uv,1.-in.uv);
 let edge=1.-smoothstep(0.,.018,min(d.x,d.y));
 let face=in.color*(1.06-.18*in.uv.y-.09*in.uv.x);
 return vec4f(mix(face,vec3f(1.),edge*.56),1.);
}`
function gpuRenderer(canvas, { device, format }) {
  const ctx = canvas.getContext('webgpu')
  if (!ctx) throw Error('No WebGPU canvas')
  ctx.configure({ device, format, alphaMode: 'premultiplied' })
  const module = device.createShaderModule({ code: shader })
  const pipeline = device.createRenderPipeline({
    layout: 'auto',
    vertex: {
      module,
      entryPoint: 'vs',
      buffers: [
        {
          arrayStride: 28,
          attributes: [
            { shaderLocation: 0, format: 'float32x2', offset: 0 },
            { shaderLocation: 1, format: 'float32x3', offset: 8 },
            { shaderLocation: 2, format: 'float32x2', offset: 20 },
          ],
        },
      ],
    },
    fragment: { module, entryPoint: 'fs', targets: [{ format }] },
  })
  const data = new Float32Array(36 * 7)
  const buffer = device.createBuffer({
    size: data.byteLength,
    usage: GPUBufferUsage.VERTEX | GPUBufferUsage.COPY_DST,
  })
  return {
    draw(list) {
      let n = 0
      for (const { points, color } of list) {
        const rgb = [1, 3, 5].map(
          (i) => parseInt(color.slice(i, i + 2), 16) / 255,
        )
        for (const i of [0, 1, 2, 0, 2, 3]) {
          const [x, y] = points[i]
          data.set(
            [
              (x * 2) / canvas.width - 1,
              1 - (y * 2) / canvas.height,
              ...rgb,
              +(i === 1 || i === 2),
              +(i >= 2),
            ],
            n,
          )
          n += 7
        }
      }
      device.queue.writeBuffer(buffer, 0, data)
      const encoder = device.createCommandEncoder()
      const pass = encoder.beginRenderPass({
        colorAttachments: [
          {
            view: ctx.getCurrentTexture().createView(),
            loadOp: 'clear',
            clearValue: [0, 0, 0, 0],
            storeOp: 'store',
          },
        ],
      })
      pass.setPipeline(pipeline)
      pass.setVertexBuffer(0, buffer)
      pass.draw(36)
      pass.end()
      device.queue.submit([encoder.finish()])
    },
    dispose() {
      buffer.destroy()
      ctx.unconfigure()
    },
  }
}
function software(canvas) {
  const ctx = canvas.getContext('2d')
  return {
    draw(list) {
      ctx.clearRect(0, 0, canvas.width, canvas.height)
      for (const { points, color } of list) {
        ctx.beginPath()
        for (const [x, y] of points) ctx.lineTo(x, y)
        ctx.closePath()
        ctx.fillStyle = color
        ctx.fill()
        ctx.strokeStyle = '#ffffff90'
        ctx.stroke()
      }
    },
    dispose() {},
  }
}
export function cube(host, graphics) {
  let canvas = document.createElement('canvas'),
    renderer
  if (graphics)
    try {
      renderer = gpuRenderer(canvas, graphics)
    } catch (e) {
      console.warn(e)
      canvas = document.createElement('canvas')
    }
  host.dataset.renderer = renderer ? 'WebGPU' : 'Canvas 2D'
  host.title = host.dataset.renderer + ' · Drag to rotate'
  if (!renderer) renderer = software(canvas)
  host.style.cssText +=
    ';background:radial-gradient(ellipse at center,#40316a,#1b1637);cursor:grab;touch-action:none'
  canvas.style.cssText = 'width:100%;height:100%;display:block'
  const label = document.createElement('span')
  label.style.cssText =
    'position:absolute;bottom:9px;left:0;right:0;text-align:center;font:500 11px system-ui;color:#e3d9ff;pointer-events:none'
  label.textContent = 'Drag to spin'
  host.append(canvas, label)
  host.setAttribute('aria-label', 'Spinning cube. Drag to rotate.')
  let pitch = -0.48,
    yaw = 0.65,
    last = 0,
    drag,
    frame,
    velocity = 0.48
  function animate(now) {
    frame = requestAnimationFrame(animate)
    const dt = Math.min(0.05, (now - last) / 1000)
    last = now
    if (!host.clientWidth || !host.clientHeight || host.closest('[inert]'))
      return
    const scale = Math.min(
      devicePixelRatio,
      2,
      2048 / Math.max(host.clientWidth, host.clientHeight),
    )
    const w = Math.round(host.clientWidth * scale),
      h = Math.round(host.clientHeight * scale)
    if (canvas.width !== w) canvas.width = w
    if (canvas.height !== h) canvas.height = h
    if (!drag) {
      yaw += velocity * dt
      velocity += (0.48 - velocity) * (1 - Math.exp(-2 * dt))
    }
    renderer.draw(mesh(pitch, yaw, w, h))
  }
  host.onpointerdown = (e) => {
    if (e.button !== 0) return
    host.setPointerCapture(e.pointerId)
    drag = e
    host.style.cursor = 'grabbing'
  }
  host.onpointermove = (e) => {
    if (!drag || drag.pointerId !== e.pointerId) return
    const dx = (e.clientX - drag.clientX) * 0.015
    yaw += dx
    pitch -= (e.clientY - drag.clientY) * 0.015
    velocity = Math.min(
      6,
      Math.max(-6, (dx * 1000) / Math.max(8, e.timeStamp - drag.timeStamp)),
    )
    drag = e
  }
  host.onlostpointercapture =
    host.onpointerup =
    host.onpointercancel =
      () => {
        drag = null
        host.style.cursor = 'grab'
      }
  frame = requestAnimationFrame(animate)
  return () => {
    cancelAnimationFrame(frame)
    renderer.dispose()
  }
}
