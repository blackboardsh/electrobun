import {baseSDK, fullSDK} from './sdk-files.js'
import { accessibility } from './accessibility.js'
import { sceneResources } from './indexed.js'
import { mountViews } from './views.js'
import { syncCursor } from '../gpu-ui/cursor.js'
import { surface } from '../gpu-ui/surface.js'
import { gpuCanvas, pipeline } from '../gpu-ui/webgpu.js'

export async function loadRuntime(fetchAsset = fetch, {components = false} = {}) {
  async function asset(name) {
    const response = await fetchAsset(name)
    if (!response.ok) throw Error('Missing asset ' + name)
    return response
  }
  const [module, font, graphics, guest, sdk] = await Promise.all([
    asset('ui.wasm')
      .then((r) => r.arrayBuffer())
      .then((b) => WebAssembly.compile(b)),
    asset('Roboto-Subset.ttf').then((r) => r.arrayBuffer()),
    asset('ui.wgsl')
      .then((r) => r.text())
      .then(pipeline)
      .catch((e) => {
        console.warn(e)
        return null
      }),
    asset('guest.js').then((r) => r.blob()),
    Promise.all((components ? fullSDK : baseSDK).map(async name =>
      [name, await (await asset(name)).text()])).then(Object.fromEntries),
  ])
  // Keep the worker script available for fresh runs while offline.
  const url = URL.createObjectURL(
    new Blob([guest], { type: 'text/javascript' }),
  )
  return { module, font: new Uint8Array(font), graphics, url, sdk }
}

export function prepare(runtime, compiled, files, onFault) {
  const worker = new Worker(runtime.url, { type: runtime.workerType ?? 'module' })
  const passes = WebAssembly.Module.imports(compiled).some(i => i.module === 'hop' && i.name === 'pass')
  const root = document.createElement('div')
  root.tabIndex = 0
  root.setAttribute(
    'aria-label',
    'Spark app',
  )
  root.className = 'surface'
  const signals = new Map(),
    handlers = new Map()
  let view,
    layers,
    ui,
    copy,
    timer,
    raf,
    observer,
    dead = false,
    pending = 0
  let capture
  // WebGPU invalidates the current textures after presentation. Read the
  // UI and Thunder layers in the same turn, immediately after submission.
  function flushCapture() {
    const request = capture
    capture = null
    if (!request) return
    try {
      const { clientWidth: w, clientHeight: h } = root
      const scale = Math.min(devicePixelRatio, 2, 2048 / Math.max(w, h))
      view.paint(Math.round(w * scale), Math.round(h * scale), scale)
      request.resolve(request.read(root))
    } catch (error) {
      request.reject(error)
    }
  }
  const desktop = runtime.desktop?.(files)
  const readsMetrics = desktop && WebAssembly.Module.imports(compiled).some(
    i => i.module === 'hop' && ['displays', 'cursorPoint', 'trayBounds', 'trayFrame', 'windowFrame', 'windowState', 'windowCommand', 'browserView'].includes(i.name),
  )
  const resources = sceneResources()
  const children = new Map()
  const frames = new Set()
  const animate = WebAssembly.Module.exports(compiled).some(e => e.name === 'frame' && e.kind === 'function')
  function ticker(id) {
    if (!animate) return null
    let nextTick = 0
    return (...args) => {
      if (dead || frames.has(id)) return false
      // A passive companion needs no high-refresh worker loop. Declining
      // the tick lets Thunder accumulate elapsed time for the next frame.
      if (!id && run.pointerPassthrough) {
        const now = performance.now()
        if (now < nextTick) return false
        nextTick = now + 1000 / 30 - 1
      }
      frames.add(id)
      send('frame', undefined, args, false, id)
      return true
    }
  }
  const run = {
    desktop, webview: runtime.webview,
    childUI: desktop && ((id, host, html, css) => {
      const child = childSurface(runtime, compiled, host, html, css,
        name => send(name, undefined, undefined, false, id), fail, ticker(id), passes, () => {
          resources.forget(child)
          children.delete(id)
          if (!dead) worker.postMessage({ releaseScene: id })
        })
      children.set(id, child)
      return child
    }),
    invoke(handler, ...args) {
      if (!WebAssembly.Module.exports(compiled).some(e => e.kind === 'function' && e.name === handler))
        throw Error('Missing desktop handler: ' + handler)
      send(handler, undefined, args)
    },
    captureFrame(read) {
      return new Promise((resolve, reject) => {
        if (dead || capture || !root.isConnected) return reject(Error("Preview not ready"))
        capture = { read, resolve, reject }
        if (!root.querySelector('[data-renderer="WebGPU"]')) return flushCapture()
        const request = capture
        setTimeout(() => {
          if (request === capture) {
            capture = null
            reject(Error("No active GPU frame"))
          }
        }, 2500)
      })
    },
    root,
    title: 'Hop',
    tray: '',
    menu: new Map(),
    select(handler) {
      if (run.menu.has(handler)) send(handler)
    },
    dispose,
    ready: null,
    attach,
  }
  let resolve, reject
  run.ready = new Promise((ok, fail) => {
    resolve = ok
    reject = fail
  })
  function dispose() {
    dead = true
    desktop?.dispose()
    capture?.reject(Error("Preview closed"))
    capture = null
    worker.terminate()
    clearTimeout(timer)
    cancelAnimationFrame(raf)
    observer?.disconnect()
    layers?.dispose()
    view?.dispose()
    root.remove()
  }
  function fail(error) {
    if (dead) return
    if (resolve) {
      reject(error)
      dispose()
    } else {
      worker.terminate()
      clearTimeout(timer)
      onFault(error)
    }
  }
  // Snapshot editable fields only on actions. The guest runs in a worker
  // and cannot synchronously query the UI document.
  const fieldIds = Array.from(files['view.html'].matchAll(/<(?:input|textarea|select|file-tree|virtual-list)\b[^>]*?\sid=["']([^"']+)["']/gi), m => m[1])
  let buffer
  function snapshot() {
    if (!ui || !fieldIds.length) return
    buffer ??= ui.alloc(8192)
    if (!buffer) throw Error('Unable to read fields')
    const fields = new Map()
    for (const id of fieldIds) {
      const n = ui.fieldValue(...copy(id), buffer, 8192)
      fields.set(id, new Uint8Array(ui.memory.buffer, buffer, n).slice())
    }
    return fields
  }
  function armWatchdog() {
    timer = setTimeout(() => fail(Error('App stopped after 2 seconds without a response')), 2000)
  }
  function send(event, module, args, completion = false, child = 0) {
    // Each mounted scene already has one outstanding frame at most. Keep
    // the input budget independent so busy scenes cannot starve other windows.
    if (dead || (!completion && event !== 'frame' && pending - frames.size >= 16)) return
    if (!pending++) armWatchdog()
    const state = event === 'frame' && !readsMetrics ? undefined : desktop?.state(readsMetrics, event === 'frame')
    if (child && state?.handles) state.handles.currentUI = child
    worker.postMessage({ event, module, args, child,
      snapshot: module ? desktop?.snapshot : undefined,
      state,
      fields: event === 'frame' ? undefined : snapshot() })
  }
  function bind(commands) {
    view = createSurface(runtime, root, (id) => send(handlers.get(id)), repaint)
    ui = view.ui
    copy = view.copy
    bindHandlers(compiled, files['view.html'], ui, copy, handlers)
    if (ui.touchInput && files['view.html'].includes('data-eb-refresh')) root.style.touchAction = 'none'
    // Signal bindings must exist before mount, but editable fields don't
    // exist until the document is mounted. Apply initial values afterwards.
    update(commands.filter(command => command.kind !== 'setValue'))
    const firstChild = commands.find(c => c.kind === 'windowCommand' && c.value.op === 0)
    const firstTray = commands.find(c => c.kind === 'sparkTray' && c.value.op === 0)
    run.trayOnly = !!(run.tray || firstTray || firstChild) && !commands.some(c => c.kind === 'window')
    if (run.trayOnly) run.title = run.tray || firstTray?.value.title || firstChild?.value.text || 'Spark'
    // Launch option only. Later events cannot change window hit testing.
    for (const command of commands)
      if (command.kind === 'pointerPassthrough') run.pointerPassthrough = command.value
    if (run.transparent || passes) ui.setTransparent(true)
    if (!ui.mount(...copy(files['view.html']), ...copy(files['style.css'])))
      throw Error('Check view.html and style.css')
    update(commands.filter(command => command.kind === 'setValue'))
    view.enableAccessibility(repaint, fail)
    layers = mountViews(root, view, runtime, ticker(0), passes)
    paint(400, 270, 1)
  }
  function update(commands, child = 0) {
    for (const { kind, name, value } of commands) {
      if (kind === 'frame') resources.draw(child ? children.get(child) : layers, value)
      if (kind === 'setValue') ui.setField(...copy(name), ...copy(value))
      if (['navigate', 'back', 'forward', 'reload'].includes(kind)) layers?.navigate(kind, name)
      if (kind === 'openExternal' && name.startsWith('https://')) runtime.openExternal?.(name)
      if (kind === 'size') run.size = value
      if (kind === 'transparent') run.transparent = value
      if (kind === 'alwaysOnTop') run.alwaysOnTop = value
      if (kind === 'window') run.title = name
      if (kind === 'tray') run.tray = name
      if (kind === 'menu') {
        const { handler, checked } = value
        if (
          !WebAssembly.Module.exports(compiled).some(
            (e) => e.kind === 'function' && e.name === handler,
          )
        )
          throw Error('Missing tray handler: ' + handler)
        if (!run.menu.has(handler) && run.menu.size >= 32)
          throw Error('Too many tray menu items')
        run.menu.set(handler, { label: name, checked })
        run.onMenuChange?.()
      }
      if (kind !== 'signal') {
        if (kind !== 'frame') desktop?.dispatch({ kind, name, value })
        continue
      }
      applySignal(ui, copy, signals, name, value)
    }
  }
  function paint(w, h, scale) {
    run.renderer = view.paint(w, h, scale)
    layers.layout()
  }
  function repaint() {
    if (dead || raf) return
    raf = requestAnimationFrame(() => {
      raf = 0
      const { clientWidth: w, clientHeight: h } = root
      if (!w || !h) return
      const s = Math.min(devicePixelRatio, 2, 2048 / Math.max(w, h))
      try {
        paint(Math.round(w * s), Math.round(h * s), s)
      } catch (e) {
        fail(e)
      }
    })
  }
  function attach() {
    layers.attach()
    observer = new ResizeObserver(repaint)
    observer.observe(root)
    if (!run.pointerPassthrough) attachInput(root, ui, copy, passes, repaint, fail, runtime.mobileInput)
    repaint()
  }
  worker.onerror = (e) => fail(Error(e.message || 'Guest Worker failed'))
  worker.onmessage = ({ data }) => {
    if (dead) return
    if (data.timerComplete && desktop) {
      send('@timer', undefined, [data.timerComplete], true)
      return
    }
    if (data.httpComplete && desktop) {
      const { handler, id } = data.httpComplete
      // Keep the normal guest watchdog and field snapshot behavior. Allow
      // completions to arrive even when the input queue is saturated.
      send(handler, undefined, [id], true)
      return
    }
    if (data.frame) frames.delete(data.child)
    clearTimeout(timer)
    if (--pending) armWatchdog()
    try {
      if (data.error) throw Error(data.error)
      if (resolve) {
        bind(data.commands)
        resolve(run)
        resolve = null
      } else {
        update(data.commands, data.child)
        if (capture && !data.child && data.commands.some(c => c.kind === 'frame')) flushCapture()
        if (data.commands.some(c => c.kind !== 'frame' && !(run.pointerPassthrough && c.kind === 'move'))) repaint()
      }
    } catch (e) {
      fail(e)
    }
  }
  send('start', compiled)
  return run
}

// One loss observer per device. The promise must not pin disposed canvases.
const deviceStates = new WeakMap()
function deviceState(device) {
  if (!device?.lost) return
  let state = deviceStates.get(device)
  if (!state) {
    state = {lost:false}
    deviceStates.set(device,state)
    device.lost.then(() => { state.lost = true })
  }
  return state
}

// Wrap only the affected scanlines, without repacking or copying pixel rows.
// putImageData clips to the rectangle within that strip.
function blit(canvas, buffer, p, stride, x, y, width, height) {
  if (!width || !height) return
  const pixels = new Uint8ClampedArray(buffer, p + y * stride * 4, stride * height * 4)
  canvas.getContext('2d').putImageData(new ImageData(pixels, stride, height), 0, y, x, 0, width, height)
}

// A document surface has its own UI instance and a shared graphics device.
// No application Worker or template bindings are needed for a static page.
export function createSurface(runtime, root, dispatch = () => {}, invalidate) {
  const hardware = document.createElement('canvas')
  const software = document.createElement('canvas')
  hardware.hidden = software.hidden = true
  root.append(hardware, software)

  let gpu, semantics, graphics = runtime.graphics, presentedScale
  const state = deviceState(graphics?.device)
  const view = surface(runtime.module, runtime.font, dispatch, (...args) => gpu.upload(...args))
  const { ui } = view
  // Only app windows own a repaint loop. Advance the engine clock for
  // animations on either renderer and sleep between caret changes.
  const motion = invalidate && ui.setFrameTime && window.matchMedia('(prefers-reduced-motion: reduce)')
  let wake, reduced, watching = false
  function motionChanged() {
    // A tab can miss changes while hidden. Recheck on visibility without
    // waking idle windows whose last painted preference is still current.
    if (root.isConnected && !document.hidden && motion.matches !== reduced) invalidate()
  }
  function stopClock() {
    clearTimeout(wake)
    if (!watching) return
    motion.removeEventListener('change', motionChanged)
    document.removeEventListener('visibilitychange', motionChanged)
    watching = false
  }
  function suspend() {
    stopClock()
    // Older engines cannot invalidate glyph coordinates after texture loss.
    presentedScale = undefined
    if (gpu && !ui.suspendRenderer) return
    gpu?.dispose()
    gpu = undefined
    ui.suspendRenderer?.()
    hardware.width = hardware.height = software.width = software.height = 0
  }
  function paint(w, h, scale) {
    clearTimeout(wake)
    if (motion) {
      reduced = motion.matches
      ui.setFrameTime(performance.now() / 1000, reduced)
    }
    if (graphics && state?.lost) {
      gpu?.dispose()
      gpu = graphics = null
      ui.suspendRenderer?.()
      result.fallbackReason = 'device-lost'
    }
    if (graphics && !gpu) {
      try {
        gpu = gpuCanvas(hardware, graphics)
      } catch {
        result.fallbackReason = 'init-failed'
        graphics = null
      }
    }
    // Only the owner knows an earlier submission reached this canvas.
    // Reset before a draw so even a throwing submit cannot leave it valid.
    const reuse = !!state && presentedScale === scale && !hardware.hidden &&
      hardware.width === w && hardware.height === h && w > 0 && h > 0
    presentedScale = undefined
    if (gpu && hardware.width !== w) hardware.width = w
    if (gpu && hardware.height !== h) hardware.height = h
    const n = gpu && gpu.paint(ui,w,h,scale,undefined,undefined,reuse)
    if (n) presentedScale = scale
    if (gpu) result.fallbackReason = n ? undefined : 'frame-unsupported'
    if (hardware.hidden !== !n) hardware.hidden = !n
    if (software.hidden !== !!n) software.hidden = !!n
    if (!n) {
      const resized = software.width !== w || software.height !== h
      if (software.width !== w) software.width = w
      if (software.height !== h) software.height = h
      const p = ui.frame(w, h, scale)
      if (!p) throw Error('GPU UI frame failed')
      // Read after frame(), which may grow Wasm memory. A canvas resize
      // clears the destination even when the engine has retained pixels.
      if (resized || !ui.frameDamage) {
        blit(software, ui.memory.buffer, p, w, 0, 0, w, h)
      } else {
        const count = ui.frameDamageCount ? ui.frameDamageCount() : 1
        if (count) {
          const ptr = ui.frameDamageRects ? ui.frameDamageRects() : ui.frameDamage()
          const rects = new Uint32Array(ui.memory.buffer, ptr, 4 * count)
          for (let i = 0; i < rects.length; i += 4) {
            blit(software, ui.memory.buffer, p, w, rects[i], rects[i+1], rects[i+2], rects[i+3])
          }
        }
      }
    }
    syncCursor(root,ui)
    semantics?.update()
    if (invalidate && root.isConnected) {
      if (!watching && motion?.addEventListener) {
        motion.addEventListener('change', motionChanged)
        document.addEventListener('visibilitychange', motionChanged)
        watching = true
      }
      const delay = ui.nextFrameDelay?.()
      if (delay === 0) invalidate()
      else if (delay > 0) wake = setTimeout(invalidate, delay)
    }
    return n ? 'WebGPU' : 'CPU'
  }

  // A literal getter can leave the first surface captured in a shared
  // object shape. Keep this status as data so later mounts are independent.
  const result = {
    ...view,
    fallbackReason: runtime.fallbackReason,
    paint,
    suspend,
    enableAccessibility(repaint, fail, tabPanels) { semantics = accessibility(root, ui, view.copy, repaint, fail, tabPanels) },
    dispose() {
      stopClock()
      semantics?.dispose()
      gpu?.dispose()
      hardware.remove()
      software.remove()
    },
  }
  return result
}

function bindHandlers(compiled, html, ui, copy, handlers) {
  for (const match of html.matchAll(
    /\bon(?:click|input|change|dblclick|cancel|refresh|longpress)\s*=\s*\{\s*(\w+)\s*\}/g,
  )) {
    const name = match[1],
      id = handlers.size + 1
    if (
      !WebAssembly.Module.exports(compiled).some(
        (e) => e.kind === 'function' && e.name === name,
      )
    )
      throw Error('view.html references missing handler ' + name)
    if (!ui.handler(...copy(name), id)) throw Error('Unable to bind ' + name)
    handlers.set(id, name)
  }
}

function applySignal(ui, copy, signals, name, value) {
  if (!signals.has(name) && signals.size >= 128) throw Error('Too many signals')
  if (typeof value === 'string') {
    const id = ui.textValue(...copy(name), ...copy(value))
    if (!id) throw Error('Failed to update text')
    signals.set(name, id)
    return
  }
  if (!Number.isFinite(value)) throw Error('Non-finite signal value')
  if (!signals.has(name)) {
    const id = ui.number(...copy(name), value)
    if (!id) throw Error('Failed to create signal')
    signals.set(name, id)
  } else ui.set(signals.get(name), value)
}

// Both GPU UI browser hosts share one wake per opted-in touch. Listen
// outside the surface only while armed, so a second finger in another
// pane cancels the original gesture too.
export function watchLongPress(root, ui, event, repaint) {
  const ms = ui.touchHold?.(performance.now()/1000,false)
  if (!(ms > 0)) return
  const owner = new AbortController(), {signal} = owner
  let timer = setTimeout(wake,ms)
  function stop() { clearTimeout(timer); owner.abort() }
  function cancel() {
    stop()
    if (root.isConnected && ui.touchHold(0,true) === 0) repaint()
  }
  function wake() {
    if (!root.isConnected || !root.getClientRects().length || document.hidden) return cancel()
    const delay = ui.touchHold(performance.now()/1000,false)
    if (delay > 0) timer = setTimeout(wake,delay)
    else if (delay === 0) repaint()
    else stop()
  }
  document.addEventListener('pointerdown',cancel,{capture:true,signal})
  document.addEventListener('visibilitychange',cancel,{signal})
  window.addEventListener('blur',cancel,{signal})
  root.addEventListener('contextmenu',e=>{
    if (e.pointerType && e.pointerType !== 'touch') return
    e.preventDefault()
    e.stopImmediatePropagation()
  },{capture:true,signal})
  for (const type of ['pointerup','pointercancel','lostpointercapture'])
    root.addEventListener(type,e=>{ if (e.pointerId === event.pointerId) stop() },{signal})
}

function attachInput(root, ui, copy, passes, repaint, fail, mobileInput) {
  const keyboard = mobileInput?.(root, ui, copy, repaint, fail)
  let activeTouch
  const input = (kind, x = 0, y = 0, event) => {
    try {
      if (event?.pointerType === 'touch' && ui.touchInput) {
        ui.touchInput(kind, x, y, event.shiftKey, event.ctrlKey, event.altKey, event.metaKey, performance.now()/1000)
        if (kind === 1) watchLongPress(root,ui,event,repaint)
      }
      else if (event && ui.pointerInput) ui.pointerInput(kind, x, y, event.shiftKey, event.ctrlKey, event.altKey, event.metaKey, event.timeStamp / 1000)
      else ui.input(kind, x, y)
      if (kind <= 3) syncCursor(root,ui)
      repaint()
    } catch (e) {
      fail(e)
    }
  }
  for (const [i, type] of [
    'pointermove',
    'pointerdown',
    'pointerup',
    'pointerleave',
    'pointercancel',
  ].entries()) {
    root.addEventListener(type, (e) => {
      if (i === 4 && !ui.pointerInput) return
      if (e.target.closest(passes ? '.webview' : '.webview,.gpuview')) return
      if ((keyboard || e.pointerType === 'touch') && !e.isPrimary) return
      if (e.pointerType === 'touch' && ui.touchInput) {
        if (i === 1) activeTouch = e.pointerId
        else if (activeTouch !== e.pointerId) return
        if (i === 2 || i === 4) activeTouch = undefined
      }
      if (i === 1 && !passes) {
        if (!keyboard?.active()) root.focus()
        root.setPointerCapture(e.pointerId)
      }
      const r = root.getBoundingClientRect()
      // Mobile previews can scale the whole logical display to fit a pane.
      // Keep the original pointer event intact for nested GPU surfaces.
      const x = e.clientX - r.left, y = e.clientY - r.top
      if (keyboard && r.width && r.height)
        input(i, x * root.clientWidth / r.width, y * root.clientHeight / r.height, e)
      else input(i, x, y, e)
      if (keyboard && i === 2) keyboard.sync()
    })
  }
  root.addEventListener('lostpointercapture', e => {
    if (activeTouch === undefined || activeTouch !== e.pointerId) return
    activeTouch = undefined
    input(4, 0, 0, e)
  })
  root.onblur = () => { if (!keyboard) input(7) }
  root.onkeydown = (e) => {
    const overlay = passes && e.target.closest('.gpuview')
    if (e.target !== root && !overlay) return
    const primary = e.metaKey || e.ctrlKey
    const lineShortcut = e.altKey && /^Arrow(Up|Down)$/.test(e.key)
    if (e.key !== 'Tab' && !e.isComposing && (!e.altKey || lineShortcut)) {
      const printable = !primary && [...e.key].length === 1
      if ((printable || ['Backspace','Delete','Home','End','ArrowLeft','ArrowRight','ArrowDown','ArrowUp','PageDown','PageUp','Enter'].includes(e.key) || (primary && (['a','d','/'].includes(e.key.toLowerCase()) || (e.shiftKey && e.key.toLowerCase() === 'l')))) &&
          ui.editKey(...copy(e.key), e.shiftKey, primary, printable, e.altKey, /Linux/.test(navigator.platform))) {
        e.preventDefault()
        repaint()
        return
      }
    }
    if (overlay) return
    if (e.key === 'Tab') {
      e.preventDefault()
      input(4, +e.shiftKey)
    }
    if (e.key === 'Enter' || e.key === ' ') {
      e.preventDefault()
      input(ui.semantics && e.key === ' ' ? 8 : 5)
    }
  }
  root.onkeyup = (e) => {
    if (e.target !== root) return
    if (e.key === 'Enter' || e.key === ' ') input(ui.semantics && e.key === ' ' ? 9 : 6)
  }
}

// One GPU UI instance per child. Child documents share the app's worker
// and graphics device, never the main document's UI memory or handler table.
function childSurface(runtime, compiled, host, html, css, invoke, fail, tick, passes, release) {
  const root = document.createElement('div')
  root.tabIndex = 0
  root.className = 'surface'
  root.style.cssText = 'position:absolute;inset:0;overflow:hidden'
  const handlers = new Map()
  const signals = new Map()
  const view = createSurface(runtime, root, id => invoke(handlers.get(id)), repaint)
  const { ui, copy } = view
  const fields = Array.from(html.matchAll(/<(?:input|textarea|select|file-tree|virtual-list)\b[^>]*?\sid=["']([^"']+)["']/gi), m => m[1])
  const decoder = new TextDecoder()
  let layers
  let mounted = false, dead = false, raf = 0, buffer
  const observer = new ResizeObserver(repaint)
  function repaint() {
    if (raf || dead || !mounted) return
    raf = requestAnimationFrame(() => {
      raf = 0
      const { clientWidth: w, clientHeight: h } = root
      if (!w || !h) return
      const scale = Math.min(devicePixelRatio, 2, 2048 / Math.max(w, h))
      try {
        view.paint(Math.round(w * scale), Math.round(h * scale), scale)
        layers.layout()
      } catch (error) { fail(error) }
    })
  }
  // Let the rest of the command batch seed template signals before mounting.
  queueMicrotask(() => {
    if (dead) return
    try {
      bindHandlers(compiled, html, ui, copy, handlers)
      if (ui.touchInput && html.includes('data-eb-refresh')) root.style.touchAction = 'none'
      if (passes) ui.setTransparent(true)
      if (!ui.mount(...copy(html), ...copy(css))) throw Error('Check child window UI markup and styles')
      mounted = true
      host.prepend(root)
      view.enableAccessibility(repaint, fail)
      layers = mountViews(root, view, runtime, tick, passes)
      layers.attach()
      attachInput(root, ui, copy, passes, repaint, fail)
      observer.observe(root)
      repaint()
    } catch (error) { fail(error) }
  })
  return {
    draw(value) { layers?.draw(value) },
    get mounted() { return mounted },
    update(op, name, value) {
      if (op === 5) ui.setField(...copy(name), ...copy(value))
      else applySignal(ui, copy, signals, name, value)
      repaint()
    },
    fields() {
      if (!mounted || !fields.length) return
      buffer ??= ui.alloc(8192)
      if (!buffer) throw Error('Unable to read child window fields')
      const result = new Map()
      for (const name of fields) {
        const n = ui.fieldValue(...copy(name), buffer, 8192)
        result.set(name, decoder.decode(new Uint8Array(ui.memory.buffer, buffer, n)))
      }
      return result
    },
    dispose() {
      dead = true
      cancelAnimationFrame(raf)
      observer.disconnect()
      layers?.dispose()
      release()
      view.dispose()
      root.remove()
    },
  }
}
