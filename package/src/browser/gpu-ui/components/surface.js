// The web host consumes the same compiled engine as Spark OS. No guest,
// compiler, browser chrome, application shell or PTY is started by this module.
import { createSurface } from '../../hop/runtime.js'
export { createWindowRenderer } from '../window.js'
import { pipeline } from '../webgpu.js'

// The raw Wasm exports are immutable, and a shared window's functions also
// select the active document. Keep both behind this per-surface adapter.
function editorAPI(ui, invalidate, disposed) {
  if (!ui.setEditorSuggestion) return ui
  const limit = 8 * 1024 * 1024
  const valid = id => !disposed() && Number.isInteger(id) && id > 0 && id <= 0xffffffff
  return {
    ...ui,
    setEditorSuggestion(id, expected, caret, insert) {
      if (!valid(id) || typeof expected !== 'string' || typeof insert !== 'string' ||
          !Number.isInteger(caret) || caret < 0 || expected.length + insert.length > limit) return false
      const encoder = new TextEncoder()
      const source = encoder.encode(expected), suffix = encoder.encode(insert)
      const size = source.length + suffix.length
      if (size > limit || caret > source.length) return false
      const ptr = ui.alloc(Math.max(1, size))
      if (!ptr) return false
      const bytes = new Uint8Array(ui.memory.buffer, ptr, size)
      bytes.set(source)
      bytes.set(suffix,source.length)
      if (!ui.setEditorSuggestion(id,ptr,size,source.length,caret)) return false
      invalidate()
      return true
    },
    clearEditorSuggestion(id) {
      if (!valid(id)) return
      ui.clearEditorSuggestion(id)
      invalidate()
    },
    hasEditorSuggestion(id) {
      return valid(id) && !!ui.hasEditorSuggestion(id)
    },
    acceptEditorSuggestion(id) {
      // The engine dispatches one normal input event and records one undo.
      if (!valid(id) || !ui.acceptEditorSuggestion(id,limit)) return false
      invalidate()
      return true
    },
  }
}

export async function loadUI(base, {cpu = false} = {}) {
  async function asset(path) {
    const response = await fetch(new URL(path,base))
    if (!response.ok) throw Error('Cannot load ' + path)
    return response
  }
  const [module, font, graphics] = await Promise.all([
    asset('ui.wasm').then(r=>r.arrayBuffer()).then(b=>WebAssembly.compile(b)),
    asset('Roboto-Subset.ttf').then(r=>r.arrayBuffer()).then(b=>new Uint8Array(b)),
    cpu || !navigator.gpu ? null : asset('ui.wgsl').then(r=>r.text()).then(pipeline).catch(()=>null),
  ])
  return {module,font,graphics}
}

export function mountUI(host, runtime, options) {
  const root = document.createElement('div')
  root.tabIndex = 0
  root.style.cssText = 'position:relative;width:100%;height:100%;outline:0;overflow:hidden;touch-action:none'
  root.setAttribute('aria-label',options.label || 'GPU UI')
  host.append(root)
  const actions = [null]
  const dispatch = id => {
    // A handler may open another document. Let the originating Zig event unwind.
    queueMicrotask(() => { if (!dead) actions[id]?.() })
  }
  let view
  try {
    view = options.windowRenderer?.attach(root,dispatch,options) ?? createSurface(runtime,root,dispatch)
  } catch (error) { root.remove(); throw error }
  for (const canvas of root.querySelectorAll('canvas')) canvas.style.cssText = 'position:absolute;inset:0;width:100%;height:100%'
  const {ui,copy} = view
  const nodes = new Map(), numbers = new Map(), values = new Map()
  const events = new AbortController()
  let dead = false, raf = 0, renderer
  let hidden = false, timer, bodyClass = ""
  const invalidate = () => {
    if (dead || hidden) return
    if (view.invalidate) view.invalidate()
    else if (!raf) raf = requestAnimationFrame(draw)
  }
  function node(selector) {
    if (!nodes.has(selector)) {
      const id = ui.findView(...copy(selector))
      if (!id) throw Error('Missing GPU UI node '+selector)
      nodes.set(selector,id)
    }
    return nodes.get(selector)
  }
  function set(name,value) {
    if (values.get(name) === value) return
    if (typeof value === 'string') {
      if (!ui.textValue(...copy(name),...copy(value))) throw Error('Failed text binding '+name)
    } else if (numbers.has(name)) ui.set(numbers.get(name),Number(value))
    else numbers.set(name,ui.number(...copy(name),Number(value)))
    values.set(name,value)
    invalidate()
  }
  function draw() {
    raf = 0
    const w = root.clientWidth, h = root.clientHeight
    if (dead || !w || !h) return
    const scale = Math.min(devicePixelRatio || 1,options.maxScale || 2)
    options.beforePaint?.(w,h)
    renderer = view.paint(Math.round(w*scale),Math.round(h*scale),scale)
    options.afterPaint?.(renderer)
  }
  function listen(type, callback) { root.addEventListener(type,callback,{signal:events.signal}) }
  function key(key,shift=false,primary=false,printable=false,alt=false) {
    const handled = ui.editKey(...copy(key),shift,primary,printable,alt,/Linux/.test(navigator.platform))
    invalidate()
    return handled
  }
  for (const [i,type] of ['pointermove','pointerdown','pointerup','pointerleave','pointercancel'].entries()) {
    listen(type,e => {
      if (!e.isPrimary || e.button>0) return
      const r = root.getBoundingClientRect(), x = e.clientX-r.left, y = e.clientY-r.top
      if (i === 1) { root.focus({preventScroll:true}); root.setPointerCapture(e.pointerId) }
      if (!options.pointer?.(type,x,y,e)) {
        if (ui.pointerInput) ui.pointerInput(i,x,y,e.shiftKey,e.ctrlKey,e.altKey,e.metaKey,e.timeStamp/1000)
        else ui.input(i===4?3:i,x,y)
      }
      invalidate()
    })
  }
  listen('contextmenu',e=>{
    const r = root.getBoundingClientRect()
    if (ui.contextMenuAt(e.clientX-r.left,e.clientY-r.top)) {
      e.preventDefault()
      invalidate()
    }
  })
  listen('wheel',e=>{
    e.preventDefault()
    const r = root.getBoundingClientRect(), x = e.clientX-r.left, y = e.clientY-r.top
    const unit = e.deltaMode===1 ? 20 : e.deltaMode===2 ? root.clientHeight : 1
    if (!options.wheel?.(x,y,e.deltaY*unit,e.deltaX*unit)) ui.wheelAt(x,y,e.deltaX*unit,e.deltaY*unit,e.shiftKey)
    invalidate()
  })
  listen('keydown',e=>{
    if (e.target!==root || e.isComposing || (options.tabPanels && e.key==='Tab')) return
    const primary = e.metaKey || e.ctrlKey
    if (options.key?.(e)) { e.preventDefault(); return }
    if (['c','x','v'].includes(e.key.toLowerCase()) && primary) return
    if (['Meta','Control','Alt','Shift','Dead'].includes(e.key)) return
    if (key(e.key,e.shiftKey,primary,!primary && !e.altKey && [...e.key].length===1,e.altKey)) e.preventDefault()
    else if (e.key==='Tab') { ui.input(4,+e.shiftKey,0); e.preventDefault() }
    else if (e.key==='Enter' || e.key===' ') {
      const n = e.key==='Enter'?5:8
      ui.input(n,0,0); ui.input(n+1,0,0); e.preventDefault()
    }
  })
  listen('blur',()=>{ ui.input(7,0,0); invalidate() })
  listen('paste',e=>{
    if (e.target!==root) return
    const text = e.clipboardData.getData('text/plain')
    if (options.paste?.(text)) { e.preventDefault(); return }
    if (text && (ui.pasteText ? ui.pasteText(...copy(text)) : key(text,false,false,true))) {
      e.preventDefault()
      invalidate()
    }
  })
  const decoder = new TextDecoder()
  function field(id,selection=false) {
    const p = ui.fieldInfo(id)
    if (!p) return ''
    const [start,length,a,b] = new Uint32Array(ui.memory.buffer,p,5)
    return decoder.decode(new Uint8Array(ui.memory.buffer,start+(selection?Math.min(a,b):0),selection?Math.abs(a-b):length))
  }
  for (const type of ['copy','cut']) listen(type,e=>{
    if (e.target!==root) return
    const id = ui.focusedNode()
    if (!id || ui.isPassword(id)) return
    let text
    if (ui.selectionBytes) {
      const p = ui.selectionBytes()
      if (!p) return
      try {
        const [start,length] = new Uint32Array(ui.memory.buffer,p,2)
        text = decoder.decode(new Uint8Array(ui.memory.buffer,start,length))
      } finally { ui.clearSelectionBytes() }
    } else text = field(id,true)
    if (!text) return
    e.clipboardData.setData('text/plain',text)
    e.preventDefault()
    if (type==='cut') key('Backspace')
  })
  // Ignore transient reparenting and fast tab switches. Keep the document
  // live so edits and service updates can still arrive in the background.
  const observer = new ResizeObserver(() => {
    if (dead) return
    hidden = !root.clientWidth || !root.clientHeight
    clearTimeout(timer)
    if (hidden && view.invalidate) return view.suspend()
    if (hidden) {
      cancelAnimationFrame(raf)
      raf = 0
      timer = setTimeout(() => {
        if (!dead && hidden && (!root.clientWidth || !root.clientHeight)) view.suspend()
      }, 750)
    } else invalidate()
  })
  function dispose() {
    dead = true
    clearTimeout(timer)
    events.abort()
    observer.disconnect()
    cancelAnimationFrame(raf)
    view.dispose()
    root.remove()
  }
  try {
    for (const [name,handler] of Object.entries(options.actions || {})) {
      if (!ui.handler(...copy(name),actions.push(handler)-1)) throw Error('Failed action '+name)
    }
    for (const [name,value] of Object.entries(options.values || {})) set(name,value)
    for (const [name,data] of Object.entries(options.fonts || {})) {
      if (view.addFont) view.addFont(name,data)
      else if (!ui.addFont(...copy(name),...copy(data))) throw Error('Failed font '+name)
    }
    if (!ui.mount(...copy(options.html),...copy(options.css))) throw Error('Cannot mount GPU UI')
    // Host-owned tab strips can link their accessible tabs to real DOM
    // panels. Never project IDs or selectors from the GPU template itself.
    let tabPanels
    if (options.tabPanels) {
      tabPanels = new Map(Object.entries(options.tabPanels).map(([selector,panel]) => [node(selector),panel]))
      root.tabIndex = -1
    }
    view.enableAccessibility(invalidate,options.error || console.error,tabPanels)
    observer.observe(root)
    invalidate()
  } catch (error) { dispose(); throw error }
  return {
    root, ui:editorAPI(ui,invalidate,()=>dead), set, node, invalidate, dispose,
    get renderer() { return view.renderer ?? renderer },
    get bytes() { return ui.memory.buffer.byteLength },
    field: selector=>field(node(selector)),
    viewport(selector,text,runs){
      const packed=new Uint8Array(Int32Array.from(runs).buffer)
      if(!ui.setTextViewport(node(selector),...copy(text),...copy(packed)))throw Error('Invalid viewport')
    },
    setEditorDiagnostics(selector, expected, ranges) {
      if (ranges.length % 3 || ranges.length > 4096*3) return false
      for (const n of ranges) if (!Number.isInteger(n) || n < 0 || n > 0xffffffff) return false
      const packed=new Uint8Array(Uint32Array.from(ranges).buffer)
      if (!ui.setEditorDiagnostics?.(node(selector),...copy(expected),...copy(packed))) return false
      invalidate()
      return true
    },
    applyEditorCompletion(selector, expected, replacement, caret, limit=8*1024*1024) {
      if (!Number.isInteger(caret) || caret < 0 || caret > 0xffffffff ||
          !Number.isInteger(limit) || limit < 0 || limit > 0xffffffff) return false
      if (!ui.applyEditorCompletion?.(node(selector),...copy(expected),...copy(replacement),caret,limit)) return false
      invalidate()
      return true
    },
    applyEditorFormat(selector, expected, formatted, limit) {
      if (!ui.applyEditorFormat?.(node(selector),...copy(expected),...copy(formatted),limit)) return false
      invalidate()
      return true
    },
    editorCommand(selector, op, query, replacement, exact, limit) {
      const ptr = ui.editorCommand(node(selector),op,...copy(query),...copy(replacement),+exact,limit)
      const [start,length] = new Uint32Array(ui.memory.buffer,ptr,2)
      invalidate()
      return decoder.decode(new Uint8Array(ui.memory.buffer,start,length))
    },
    load(selector,value,language) {
      if (language !== undefined) ui.codeLanguage(node(selector),...copy(language))
      if (!ui.loadField(node(selector),...copy(value))) throw Error('Cannot set '+selector)
      invalidate()
    },
    focus(selector) { root.focus({preventScroll:true}); ui.focusNode(selector?node(selector):0); invalidate() },
    setImage(url,width,height,rgba) {
      if (dead) return
      if (typeof url !== 'string' || !url || !Number.isInteger(width) || !Number.isInteger(height) ||
          width <= 0 || height <= 0 || !ArrayBuffer.isView(rgba) || rgba.BYTES_PER_ELEMENT !== 1 ||
          width * height * 4 !== rgba.byteLength) throw new TypeError('Expected a key and packed RGBA8 pixels')
      const key = new TextEncoder().encode(url)
      const length = key.length + rgba.byteLength
      if (length > 0xffffffff) throw new RangeError('Image too large')
      // An allocation may grow WASM memory and detach the caller's view.
      if (rgba.buffer === ui.memory.buffer) rgba = rgba.slice()
      const ptr = ui.alloc(length)
      if (!ptr) throw Error('GPU UI ran out of memory')
      const bytes = new Uint8Array(ui.memory.buffer,ptr,length)
      bytes.set(key)
      bytes.set(rgba,key.length)
      if (!ui.setImage(ptr,length,key.length,width,height)) throw Error('Could not set GPU UI image')
      invalidate()
    },
    removeImage(url) {
      if (dead) return
      if (typeof url !== 'string' || !url) throw new TypeError('Expected an image key')
      ui.removeImage(...copy(url))
      invalidate()
    },
    markdownLinkAt(selector, x, y) {
      const p = ui.markdownLinkAt(node(selector), x, y)
      if (!p) return null
      const [start, length] = new Uint32Array(ui.memory.buffer, p, 2)
      return decoder.decode(new Uint8Array(ui.memory.buffer, start, length))
    },
    markdownCurrentLink(selector) {
      if (dead) return ''
      const p = ui.markdownCurrentLink(node(selector))
      try {
        if (!p) return ''
        const [start, length] = new Uint32Array(ui.memory.buffer, p, 2)
        return decoder.decode(new Uint8Array(ui.memory.buffer, start, length))
      } finally { ui.clearMarkdownCurrentLink() }
    },
    markdownSetLink(selector, href) {
      if (dead || typeof href !== 'string' || !ui.markdownSetLink(node(selector), ...copy(href))) return false
      invalidate()
      return true
    },
    markdownMode(selector, mode) {
      // Existing boolean callers keep styled source with visible delimiters.
      if (!ui.markdownMode(node(selector), mode === 'visual' ? 2 : +!!mode)) throw Error('Expected a Markdown textarea')
      invalidate()
    },
    markdownInTable(selector) {
      return !!ui.markdownInTable(node(selector))
    },
    markdownCommand(selector, name) {
      const changed = !!ui.markdownCommand(node(selector), ...copy(name))
      invalidate()
      return changed
    },
    scrollTo(selector, x, y) {
      const changed = !!ui.scrollTo(node(selector), x, y)
      if (changed) invalidate()
      return changed
    },
    bodyClass(value) {
      if (dead || bodyClass === value) return
      ui.bodyClass(...copy(value))
      bodyClass = value
      invalidate()
    },
    style(selector,prop,value) { ui.styleProperty(node(selector),...copy(prop),...copy(value)); invalidate() },
    bounds(selector) {
      const p = ui.viewBounds(node(selector))
      return p ? Array.from(new Float32Array(ui.memory.buffer,p,4)) : [0,0,0,0]
    },
  }
}
