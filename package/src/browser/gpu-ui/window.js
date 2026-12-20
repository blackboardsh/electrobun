// One trusted UI host, with independent layout and event scopes. Never share
// this instance with a guest app. Each region owns its entire opaque rectangle.
import {surface} from './surface.js'
import {gpuCanvas} from './webgpu.js'
import {accessibility} from '../hop/accessibility.js'

export function createWindowRenderer(host, runtime, maxScale = runtime.graphics ? 2 : 1) {
  let active, gpu, cpu, canvas, raf = 0, full = true, disposed = false
  const regions = new Set()
  const fonts = new Map()
  const engine = surface(runtime.module, runtime.font, id => active.dispatch(id),
    (...args) => gpu.upload(...args))
  const api = engine.ui
  if (!api.newDocument) throw Error('GPU UI needs a matching multi-document engine')
  function target() {
    canvas?.remove()
    canvas = document.createElement('canvas')
    canvas.setAttribute('aria-hidden','true')
    canvas.style.cssText = 'position:absolute;inset:0;width:100%;height:100%;pointer-events:none'
    host.prepend(canvas)
  }
  target()
  function fallback() {
    if (gpu) {
      gpu.dispose()
      gpu = undefined
      api.suspendRenderer()
      target()
    }
    cpu = canvas.getContext('2d')
    full = true
  }
  if (runtime.graphics) {
    try { gpu = gpuCanvas(canvas, runtime.graphics, {retained:true}) }
    catch (error) { console.warn(error); target() }
  }
  if (!gpu) fallback()
  function request() {
    if (!disposed && !raf) raf = requestAnimationFrame(flush)
  }
  function flush() {
    raf = 0
    const box = host.getBoundingClientRect()
    if (!box.width || !box.height) return
    const scale = Math.min(devicePixelRatio || 1, maxScale)
    const w = Math.round(box.width*scale), h = Math.round(box.height*scale)
    if (canvas.width !== w || canvas.height !== h) {
      canvas.width = w
      canvas.height = h
      full = true
    }
    // Read all bounds before writing to any accessibility mirrors. A move,
    // resize or removal also exposes the background under the former bounds.
    const visible = []
    for (const r of regions) {
      const b = r.root.getBoundingClientRect()
      const x = Math.round((b.left-box.left)*scale), y = Math.round((b.top-box.top)*scale)
      const width = Math.round((b.right-box.left)*scale)-x
      const height = Math.round((b.bottom-box.top)*scale)-y
      const old = r.rect
      if (width<=0 || height<=0 || x<0 || y<0 || x+width>w || y+height>h) {
        if (old) full = true
        r.rect = null
        continue
      }
      if (!old || old.x!==x || old.y!==y || old.width!==width || old.height!==height) full = true
      r.rect = {x,y,width,height}
      visible.push(r)
    }
    visible.sort((a,b)=>a.layer-b.layer)
    let updated = false
    const all = full
    full = false
    const painted = []
    for (const r of visible) {
      if (!regions.has(r)) continue
      const {x,y,width,height} = r.rect
      if (!all && !r.dirty && !painted.some(p =>
        x < p.x+p.width && y < p.y+p.height && x+width > p.x && y+height > p.y)) continue
      r.dirty = false
      r.before?.(r.root.clientWidth,r.root.clientHeight)
      if (!regions.has(r)) continue
      const n = gpu && r.ui.draw(width,height,scale)
      if (gpu && !n) {
        // The CPU path supports images and multipass layers too. A canvas
        // cannot change context type, so rebuild the whole window once.
        fallback()
        request()
        return
      }
      if (gpu) gpu.draw(new Uint8Array(api.memory.buffer,api.data(),n),scale,r.rect)
      else {
        const ptr = r.ui.frame(width,height,scale)
        if (!ptr) throw Error('GPU UI region render failed')
        cpu.putImageData(new ImageData(new Uint8ClampedArray(api.memory.buffer,ptr,width*height*4),width,height),x,y)
      }
      painted.push(r.rect)
      r.semantics?.update()
      r.after?.(gpu?'WebGPU':'CPU')
      updated = true
    }
    if (updated) gpu?.present()
  }
  function attach(root, dispatch, options) {
    if (disposed) throw Error('Closed UI window')
    const handle = api.newDocument()
    if (!handle) throw Error('Cannot create UI document')
    const r = {root,handle,dispatch,layer:options.layer || 0,dirty:true,
      before:options.beforePaint,after:options.afterPaint}
    active = r
    regions.add(r)
    // Every exported operation is synchronous. Events are dispatched to
    // the active document and user callbacks run after Zig returns.
    function select() {
      if (!r.handle) throw Error('Closed UI document')
      if (active !== r) { api.useDocument(handle); active = r }
    }
    const ui = r.ui = {memory:api.memory}
    for (const [name,fn] of Object.entries(api)) {
      if (typeof fn === 'function') ui[name] = (...args)=>{select();return fn(...args)}
    }
    function invalidate() {
      if (r.handle) { r.dirty = true; request() }
    }
    return {
      ui,copy:engine.copy,invalidate,
      get renderer(){return gpu?'WebGPU':'CPU'},
      addFont(name,data) {
        const previous = fonts.get(name)
        if (previous === data) return
        if (previous) throw Error('Use the same font resource throughout a window: '+name)
        if (!ui.addFont(...engine.copy(name),...engine.copy(data))) throw Error('Failed font '+name)
        fonts.set(name,data)
      },
      enableAccessibility(repaint,fail) { r.semantics = accessibility(root,ui,engine.copy,repaint,fail) },
      suspend() { if (r.rect) request() },
      dispose() {
        if (!r.handle) return
        r.semantics?.dispose()
        regions.delete(r)
        api.dropDocument(handle)
        active = null
        r.handle = 0
        if (r.rect) {full = true;request()}
      },
    }
  }
  return {
    attach,
    get count(){return regions.size},
    dispose(){
      disposed = true
      cancelAnimationFrame(raf)
      gpu?.dispose()
      canvas.remove()
    },
  }
}
