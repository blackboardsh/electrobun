import { fullscreen } from './passes.js'
import { indexedGPU, indexedCPU } from './indexed-renderer.js'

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
  let buffer, depth, indexed
  return {
    draw(data) {
      if (data.releases) return indexed?.release(data.releases)
      if (!data.draws && (!buffer || buffer.size < data.byteLength)) {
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
      const bg = data.background
      const clearValue = bg >= 0 ? [(bg>>16&255)/255, (bg>>8&255)/255, (bg&255)/255, 1] : [0,0,0,0]
      if (!data.draws) device.queue.writeBuffer(buffer, 0, data)
      const encoder = device.createCommandEncoder()
      const pass = encoder.beginRenderPass({
        colorAttachments: [{ view: ctx.getCurrentTexture().createView(),
          loadOp: 'clear', clearValue, storeOp: 'store' }],
        depthStencilAttachment: { view: depth.createView(), depthLoadOp: 'clear',
          depthClearValue: 1, depthStoreOp: 'discard' },
      })
      if (data.draws) {
        if (!indexed) indexed = indexedGPU(device, format)
        indexed.draw(pass, data)
      } else {
        pass.setPipeline(pipeline)
        pass.setVertexBuffer(0, buffer)
        pass.draw(data.length / 7)
      }
      pass.end()
      device.queue.submit([encoder.finish()])
    },
    dispose() {
      buffer?.destroy()
      depth?.destroy()
      indexed?.dispose()
      ctx.unconfigure()
    },
  }
}

// Approximate painter's order on devices without WebGPU.
function software(canvas) {
  const ctx = canvas.getContext('2d')
  const indexed = indexedCPU(ctx, canvas)
  return {
    draw(a) {
      if (a.releases) return indexed.release(a.releases)
      if (a.draws) return indexed.draw(a)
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
    dispose: indexed.dispose,
  }
}

// Keep all renderers on the same Key mask as electrobun/thunder.
const keyMask = {
  ArrowLeft: 1, ArrowRight: 2, ArrowUp: 4, ArrowDown: 8, ' ': 16,
  w: 32, a: 64, s: 128, d: 256, q: 512, e: 1024, Shift: 2048,
  o: 4096, l: 8192, g: 16384, r: 32768, n: 65536,
}

export function thunder(host, graphics, tick, passes = false) {
  let canvas = document.createElement('canvas'), renderer
  if (passes) renderer = fullscreen(canvas)
  else if (graphics) try {
    renderer = gpuRenderer(canvas, graphics)
  } catch (e) {
    console.warn(e)
    canvas = document.createElement('canvas')
  }
  host.dataset.renderer = passes ? 'WebGL 2' : renderer ? 'WebGPU' : 'Canvas 2D'
  if (!renderer) renderer = software(canvas)
  canvas.style.cssText = 'width:100%;height:100%;display:block'
  host.append(canvas)
  if (!tick) return renderer
  let frame, last = 0, dx = 0, dy = 0, drag
  let pointerX = 0, pointerY = 0, keys = 0
  let pressX = 0, pressY = 0, pressShift = 0
  const reducedMotion = globalThis.matchMedia?.('(prefers-reduced-motion: reduce)')
  let pressedKeys = 0, wheel = 0, secondary = false, press = false, secondaryPress = false
  if (passes) {
    host.onwheel = e => {
      e.preventDefault()
      e.stopPropagation()
      wheel += e.deltaY * (e.deltaMode ? 15.142857 : 1)
    }
    host.oncontextmenu = e => e.preventDefault()
  }
  host.tabIndex = 0
  host.onkeydown = host.onkeyup = e => {
    const down = e.type === 'keydown'
    if (down && (e.defaultPrevented || e.isComposing || e.metaKey || e.ctrlKey || e.altKey ||
        (e.target && e.target !== host))) return
    const bit = keyMask[e.key.length === 1 ? e.key.toLowerCase() : e.key]
    if (typeof bit !== 'number' || ((!down || e.repeat) && !(keys & bit))) return
    if (down && !(keys & bit)) pressedKeys |= bit
    keys = down ? keys | bit : keys & ~bit
    if (bit === keyMask.Shift) return
    e.preventDefault()
    e.stopPropagation()
  }
  function reset() {
    dx = dy = wheel = keys = pressedKeys = 0
    drag = null
    secondary = press = secondaryPress = false
  }
  host.onblur = reset
  const owner = host.ownerDocument?.defaultView
  owner?.addEventListener('blur', reset)
  function track(e) {
    if (drag && e.pointerId !== drag.pointerId) return
    const rect = host.getBoundingClientRect?.()
    if (rect?.width && rect.height) {
      pointerX = 2*(e.clientX - rect.left)/rect.width - 1
      pointerY = 1 - 2*(e.clientY - rect.top)/rect.height
    }
  }
  // A scene can follow the pointer throughout its virtual desktop.
  const desktop = host.closest?.('.desktop')
  desktop?.addEventListener('pointermove', track, true)
  host.style.touchAction = 'none'
  host.onpointerdown = e => {
    if (drag || (e.button !== 0 && !(passes && e.button === 2))) return
    track(e)
    host.focus?.({ preventScroll: true })
    host.setPointerCapture(e.pointerId)
    press = true
    pressX = pointerX
    pressY = pointerY
    // Shift may already be held when the scene receives focus. Sample the
    // modifier with the press, even if keyup beats the next accepted frame.
    pressShift = e.shiftKey ? keyMask.Shift : 0
    secondary = passes && (e.button === 2 || e.altKey)
    secondaryPress = secondary
    drag = e
  }
  host.onpointermove = e => {
    if (drag && e.pointerId !== drag.pointerId) return
    track(e)
    if (!drag) return
    dx += e.clientX - drag.clientX
    dy += e.clientY - drag.clientY
    drag = e
  }
  function releasePointer(e, cancelled) {
    if (!drag || (e && e.pointerId !== drag.pointerId)) return
    if (cancelled) {
      dx = dy = 0
      press = secondaryPress = false
    }
    drag = null
    secondary = false
  }
  host.onpointerup = e => releasePointer(e, false)
  host.onlostpointercapture = host.onpointercancel = e => releasePointer(e, true)
  function animate(now) {
    frame = requestAnimationFrame(animate)
    const w = host.clientWidth, h = host.clientHeight
    if (!w || !h) return reset()
    if (host.closest('[inert]')) {
      // A click-through desktop panel still animates, without owning input.
      // A disabled ancestor outside that panel still suspends the scene.
      reset()
      if (host.closest('[inert]:not(.spark-pointer-passthrough)')) return
    }
    if (passes && !renderer.ready()) return
    const scale = Math.min(devicePixelRatio, passes ? Math.sqrt(1e6/(w*h)) : 2, 2048 / Math.max(w,h))
    const width = Math.max(1,Math.round(w*scale)), height = Math.max(1,Math.round(h*scale))
    if (width !== canvas.width) canvas.width = width
    if (height !== canvas.height) canvas.height = height
    // A busy worker can reject several frames. Deliver even a complete tap
    // at its original position once the guest accepts the next input sample.
    const tap = press && !drag
    const sampledKeys = keys | pressedKeys
    if (tick(Math.min(passes ? .1 : .05,(now-last)/1000), w/h, dx, dy, +(!!drag || press),
        tap ? pressX : pointerX, tap ? pressY : pointerY,
        press ? (sampledKeys & ~keyMask.Shift) | pressShift : sampledKeys, w, h,
        +!!reducedMotion?.matches, width, height, wheel, +(secondary || secondaryPress))) {
      last = now
      dx = dy = wheel = pressedKeys = 0
      press = secondaryPress = false
    }
  }
  frame = requestAnimationFrame(animate)
  return {
    draw: renderer.draw,
    dispose() {
      owner?.removeEventListener('blur', reset)
      desktop?.removeEventListener('pointermove', track, true)
      cancelAnimationFrame(frame)
      renderer.dispose()
      if (passes) host.onwheel = host.oncontextmenu = null
      host.onblur = host.onkeydown = host.onkeyup = null
      host.onpointerdown = host.onpointermove = host.onpointerup =
        host.onpointercancel = host.onlostpointercapture = null
    },
  }
}
