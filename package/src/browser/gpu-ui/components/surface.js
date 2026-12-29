// The web host consumes the same compiled engine as Spark OS. No guest,
// compiler, browser chrome, application shell or PTY is started by this module.
import { registerFace } from '../fonts.js'
import { syncCursor } from '../cursor.js'
import { createSurface, watchLongPress } from '../../hop/runtime.js'
export { createWindowRenderer } from '../window.js'
import { pipeline, reportRenderer } from '../webgpu.js'
import { mountIme } from './ime.js'
import { mountTextDrag } from './text-drag.js'
import { treeEvent } from './tree.js'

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

// Trusted hosts own consent, decoding and slot lifetime. A handle only
// authorizes the same occurrence in the same control, even after wrapping,
// editing adjacent text or inserting another image with the same URL.
export function markdownImageTools({ui, copy, node, invalidate, disposed}) {
  const decoder = new TextDecoder()
  const owners = new WeakMap()
  const modes = new Map(['initial','loading','failed','loaded','blocked'].map((name,i)=>[name,i]))
  function info(id,index) {
    const p = ui.markdownImageInfo(id,index)
    if (!p) return null
    const buffer = ui.memory.buffer
    const [start,end,ap,an,tp,tn,sp,sn,occurrence] = new Uint32Array(buffer,p,9)
    const read = (ptr,len) => len ? decoder.decode(new Uint8Array(buffer,ptr,len)) : ''
    const image = Object.freeze({index,start,end,occurrence,alt:read(ap,an),title:read(tp,tn),src:read(sp,sn)})
    owners.set(image,id)
    return image
  }
  function current(id,image) {
    if (owners.get(image) !== id) return null
    function match(index) {
      const p = ui.markdownImageInfo(id,index)
      if (!p) return null
      const bytes = new Uint32Array(ui.memory.buffer,p,9)
      return bytes[8] === image.occurrence ? {index,start:bytes[0],end:bytes[1]} : null
    }
    const original = match(image.index)
    if (original) return original
    const count = ui.markdownImageCount(id)
    for (let i=0;i<count;i++) {
      const entry = match(i)
      if (entry) return entry
    }
    return null
  }
  return {
    markdownImages(selector) {
      if (disposed()) return []
      const id = node(selector)
      return Array.from({length:ui.markdownImageCount(id)},(_,i)=>info(id,i))
    },
    markdownImageAt(selector,x,y) {
      if (disposed() || !Number.isFinite(x) || !Number.isFinite(y)) return null
      const id = node(selector)
      const hit = ui.markdownImageAt(id,x,y)
      return hit ? info(id,hit-1) : null
    },
    markdownImageBounds(selector,image) {
      if (disposed()) return null
      const id = node(selector), entry = current(id,image)
      if (!entry) return null
      const p = ui.markdownImageBounds(id,entry.index)
      if (!p) return null
      const [x,y,w,h,bx,by,bw,bh] = new Float32Array(ui.memory.buffer,p,8)
      return {x,y,w,h,button:bw && bh ? {x:bx,y:by,w:bw,h:bh} : null}
    },
    setMarkdownImage(selector,image,state,slot='') {
      if (disposed() || !modes.has(state) || typeof slot !== 'string') return false
      if (state === 'loaded' ? !slot.startsWith('slot:') : !!slot) return false
      const id = node(selector), entry = current(id,image)
      if (!entry) return false
      const [ptr,len] = slot ? copy(slot) : [0,0]
      if (!ui.setMarkdownImage(id,entry.index,entry.start,entry.end,modes.get(state),ptr,len,image.occurrence)) return false
      invalidate()
      return true
    },
  }
}

export async function loadUI(base, {cpu = false, fontName = 'Roboto-Subset.ttf'} = {}) {
  async function asset(path) {
    const response = await fetch(new URL(path,base))
    if (!response.ok) throw Error('Cannot load ' + path)
    return response
  }
  async function graphicsBackend() {
    if (cpu) return {graphics:null,fallbackReason:'forced'}
    if (!navigator.gpu) return {graphics:null,fallbackReason:'webgpu-unavailable'}
    try {
      const shader = await asset('ui.wgsl')
      const graphics = await pipeline(await shader.text())
      return graphics ? {graphics} : {graphics:null,fallbackReason:'adapter-unavailable'}
    } catch {
      return {graphics:null,fallbackReason:'init-failed'}
    }
  }
  const [module, font, backend] = await Promise.all([
    asset('ui.wasm').then(r=>r.arrayBuffer()).then(b=>WebAssembly.compile(b)),
    asset(fontName).then(r=>r.arrayBuffer()).then(b=>new Uint8Array(b)),
    graphicsBackend(),
  ])
  return {module,font,...backend}
}

// Bits 0–3 are DOM modifiers. The two platform bits configure the
// editor's accelerators and are masked out of guest events in patch.zig.
export function keyboardModifiers(event, platform = navigator.platform) {
  return +event.shiftKey | (+event.ctrlKey << 1) | (+event.altKey << 2) | (+event.metaKey << 3) |
    (/Linux/.test(platform) ? 16 : /Mac|iPhone|iPad|iPod/.test(platform) ? 32 : 0)
}

export function mountUI(host, runtime, options) {
  const root = document.createElement('div')
  root.tabIndex = 0
  root.style.cssText = 'position:relative;width:100%;height:100%;outline:0;overflow:hidden;touch-action:none'
  root.setAttribute('aria-label',options.label || 'GPU UI')
  host.append(root)
  const actions = [null]
  const dispatch = id => {
    if (options.dispatch) return options.dispatch(id, view.ui)
    // A handler may open another document. Let the originating Zig event unwind.
    const row = treeEvent(view.ui)
    queueMicrotask(() => {
      if (dead) return
      if (row) actions[id]?.(row)
      else actions[id]?.()
    })
  }
  let view
  try {
    view = options.windowRenderer?.attach(root,dispatch,{...options,afterPaint}) ?? createSurface(runtime,root,dispatch)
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
    afterPaint(renderer)
  }
  function afterPaint(renderer) {
    reportRenderer(root,renderer,view.fallbackReason ?? runtime.fallbackReason)
    options.afterPaint?.(renderer)
    if (!dead) ime.sync()
  }
  function listen(type, callback) { root.addEventListener(type,callback,{signal:events.signal}) }
  function key(name,event={},printable=false,committed=false) {
    const mods = keyboardModifiers(event)
    const handled = ui.editKeyWithModifiers
      ? ui.editKeyWithModifiers(...copy(name),mods,printable,committed)
      : ui.editKey(...copy(name),!!(mods&1),!!(mods&10),printable,!!(mods&4),!!(mods&16),committed)
    invalidate()
    return handled
  }
  const ime = mountIme(root,ui,(text,committed)=>key(text,{},true,committed),options.textInput)
  let pressed
  // A mouse chord is one browser pointer gesture. Only opted-in controls
  // receive all of its button transitions. An ordinary middle press can
  // still be observed (1) or consumed (2) without entering chord mode (3).
  let mousePress = 0, mouseDefaults = 0, mouseHeld = 0, partialRelease = false, outside
  const textDrag=options.textDrag && mountTextDrag(root,ui,listen,options.textDrag,invalidate,()=>{
    pressed=undefined
    syncCursor(root,ui)
    ime.sync()
  })
  function clearMousePress() {
    outside?.abort()
    outside = pressed = undefined
    mousePress = mouseHeld = 0
    partialRelease = false
  }
  // Chromium can release DOM capture on an intermediate mouseup. Events
  // already targeted outside the canvas can race its renewal. Follow only
  // the same pointer and only for the remainder of this captured chord.
  function followRelease() {
    if (outside) return
    outside = new AbortController()
    for (const [type,kind] of [['pointermove',0],['pointerup',2],['pointercancel',4]]) {
      window.addEventListener(type,e=>{
        if (e.pointerId !== pressed || e.pointerType !== 'mouse' || e.composedPath().includes(root)) return
        if (!root.isConnected || !ui.hasInternalDrag()) return cancelPress(e)
        const r = root.getBoundingClientRect()
        e.stopPropagation()
        mouseInput(kind,e,e.clientX-r.left,e.clientY-r.top)
      },{capture:true,signal:outside.signal})
    }
  }
  function cancelPress(e) {
    if (pressed === undefined || (e.type === 'lostpointercapture' && e.pointerId !== pressed)) return
    // Some browsers implicitly release DOM capture between buttons of a
    // chord. Renew it only at that transition, while the same buttons remain
    // held. Explicit loss, user cancellation and window blur still cancel.
    if (partialRelease && e.type === 'lostpointercapture' && e.pointerType === 'mouse' &&
        e.buttons === mouseHeld && root.isConnected && ui.hasInternalDrag?.()) {
      partialRelease = false
      try {
        root.setPointerCapture(pressed)
        if (root.hasPointerCapture(pressed)) return followRelease()
      } catch {} // The browser no longer considers this pointer active.
    }
    if (e.type==='lostpointercapture' && textDrag?.transfer(e)) return
    textDrag?.reset()
    if (mousePress) ui.mouseButtonsInput(4,0,0,0,0,false,false,false,false,e.timeStamp/1000)
    else if (ui.pointerInput) ui.pointerInput(4,0,0,false,false,false,false,e.timeStamp/1000)
    else ui.input(3,0,0)
    clearMousePress()
    syncCursor(root,ui)
    invalidate()
  }
  function mouseInput(i,e,x,y) {
    const mode = ui.mouseButtonsInput(i,x,y,e.button,e.buttons,e.shiftKey,e.ctrlKey,e.altKey,e.metaKey,e.timeStamp/1000)
    if (i === 1 && mode) {
      mousePress = mode
      pressed = e.pointerId
      if (e.button !== 0) {
        if (mode === 3) ime.focusRoot()
        root.setPointerCapture(e.pointerId)
      }
    }
    if (!mousePress) return false
    partialRelease = mousePress === 3 && !!e.buttons && !!(mouseHeld & ~e.buttons)
    mouseHeld = e.buttons
    if (mousePress === 3) mouseDefaults |= e.buttons | (e.button === 2 ? 2 : e.button === 1 ? 4 : 0)
    if (mousePress === 2) mouseDefaults |= 4
    if (mousePress !== 1 && i === 1) e.preventDefault()
    if ((i === 2 && !e.buttons) || i === 4) clearMousePress()
    syncCursor(root,ui)
    if (i !== 0) ime.sync()
    invalidate()
    return true
  }
  listen('lostpointercapture',cancelPress)
  window.addEventListener('blur',cancelPress,{signal:events.signal})
  for (const [i,type] of ['pointermove','pointerdown','pointerup','pointerleave','pointercancel'].entries()) {
    listen(type,e => {
      // Mouse and touch can each have a primary pointer at the same time.
      if (!e.isPrimary || (mousePress && pressed !== e.pointerId)) return
      const r = root.getBoundingClientRect(), x = e.clientX-r.left, y = e.clientY-r.top
      if (i === 1) {
        if (mousePress) cancelPress(e)
        mouseDefaults = 0
        if (e.button === 0) { ime.focusRoot(); root.setPointerCapture(e.pointerId) }
      }
      if (ui.mouseButtonsInput && e.pointerType === 'mouse' &&
          (i === 1 || (mousePress && pressed === e.pointerId)) && mouseInput(i,e,x,y)) return
      if (e.button > 0) return
      if ((i===3 || i===4) && textDrag?.transfer(e)) return
      if ((i === 2 || i === 4) && pressed === e.pointerId) {
        textDrag?.reset()
        pressed = undefined
      }
      if (!options.pointer?.(type,x,y,e)) {
        if (i === 1) pressed = e.pointerId
        if (e.pointerType === 'touch' && ui.touchInput) {
          ui.touchInput(i,x,y,e.shiftKey,e.ctrlKey,e.altKey,e.metaKey,performance.now()/1000)
          if (i === 1) watchLongPress(root,ui,e,invalidate)
        } else if (i === 0 && ui.movePointer) {
          const dirty = ui.movePointer(x,y,e.shiftKey,e.ctrlKey,e.altKey,e.metaKey,e.timeStamp/1000)
          // Moving within a textarea (e.g. across a link) need not repaint.
          syncCursor(root,ui)
          if (!dirty) return
        } else if (ui.pointerInput) ui.pointerInput(i,x,y,e.shiftKey,e.ctrlKey,e.altKey,e.metaKey,e.timeStamp/1000)
        else ui.input(i===4?3:i,x,y)
        if (i===1) textDrag?.arm(e)
        if (i!==0) syncCursor(root,ui)
      }
      if (i === 1 || i === 2) ime.sync()
      invalidate()
    })
  }
  // Default mouse focus would move from the IME input back to the canvas.
  listen('mousedown',e=>{
    if (e.button === 1 && (mouseDefaults & 4)) e.preventDefault()
    if (!e.button && !textDrag?.armed && ime.active() && (e.target === root || e.target.tagName === 'CANVAS')) e.preventDefault()
  })
  listen('auxclick',e=>{
    if (e.button === 1 && (mouseDefaults & 4)) e.preventDefault()
  })
  listen('contextmenu',e=>{
    if (e.button === 2 && (mouseDefaults & 2)) { e.preventDefault(); return }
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
  function keydown(e) {
    const primary = e.metaKey || e.ctrlKey
    if (options.key?.(e)) { e.preventDefault(); return }
    if (['c','x','v'].includes(e.key.toLowerCase()) && primary) return
    if (['Meta','Control','Alt','Shift','Dead'].includes(e.key)) return
    if (key(e.key,e,!primary && !e.altKey && [...e.key].length===1)) e.preventDefault()
    else if (e.key==='Tab') { ui.input(4,+e.shiftKey,0); e.preventDefault() }
    else if (e.key==='Enter' || e.key===' ') {
      const n = e.key==='Enter'?5:8
      ui.input(n,0,0); ui.input(n+1,0,0); e.preventDefault()
    }
  }
  listen('keydown',e=>{
    if (ime.skipKey(e) || (options.tabPanels && e.key==='Tab')) return
    const id = ui.focusedNode()
    keydown(e)
    if (!dead && id !== ui.focusedNode()) ime.sync()
  })
  if (options.keyup) listen('keyup',e=>{ if (!ime.skipKey(e)) options.keyup(e) })
  listen('focus',invalidate)
  listen('focusout',e=>{
    if (!ime.leaves(e)) return
    ime.clear()
    ui.input(7,0,0)
    invalidate()
  })
  listen('paste',e=>{
    if (!ime.clipboard(e)) return
    const text = e.clipboardData?.getData('text/plain')
    if (!text) return
    if (options.paste && !ime.secret(ui.focusedNode()) && options.paste(text)) { e.preventDefault(); return }
    const value = ui.isMultilineText?.(ui.focusedNode()) ? text.replace(/\r\n?/g,'\n') : text
    if (ui.pasteText ? ui.pasteText(...copy(value)) : key(value,{},true)) {
      e.preventDefault()
      invalidate()
    }
  })
  // Native text drags land on the canvas. Accept only plain text for
  // a writable, non-private field under the pointer.
  for (const type of ['dragover','drop']) listen(type,e=>{
    const data = e.dataTransfer
    if (e.defaultPrevented || !data?.types || !ui.textDropOffset || ui.hasInternalDrag?.() ||
        (e.target !== root && (e.target.tagName !== 'CANVAS' || e.target.parentNode !== root))) return
    const types = Array.from(data.types)
    if (types.includes('Files') || !types.includes('text/plain')) return
    const r = root.getBoundingClientRect(), x = e.clientX-r.left, y = e.clientY-r.top
    const id = ui.hitTest(x,y)
    if (!id || !ime.acceptsDrop(id)) return
    e.preventDefault()
    data.dropEffect = 'copy'
    if (type === 'dragover') return
    const text = data.getData('text/plain')
    if (!text) return
    const at = ui.textDropOffset(id,x,y)
    if (at < 0) return
    ime.focusRoot()
    ui.focusNode(id)
    if (ui.focusedNode() === id && ime.acceptsDrop(id) && ui.setSelectionRange(id,at,at)) {
      ui.pasteText(...copy(ui.isMultilineText(id) ? text.replace(/\r\n?/g,'\n') : text))
    }
    ime.sync()
    invalidate()
  })
  const decoder = new TextDecoder()
  function field(id,selection=false) {
    const p = ui.fieldInfo(id)
    if (!p) return ''
    const [start,length,a,b] = new Uint32Array(ui.memory.buffer,p,5)
    return decoder.decode(new Uint8Array(ui.memory.buffer,start+(selection?Math.min(a,b):0),selection?Math.abs(a-b):length))
  }
  for (const type of ['copy','cut']) listen(type,e=>{
    if (!ime.clipboard(e)) return
    const id = ui.focusedNode()
    if (!id || ime.secret(id) || !e.clipboardData) return
    let text, lines=false
    if (ui.selectionBytes) {
      let p = ui.selectionBytes()
      if (!p && ui.clipboardLines) { p = ui.clipboardLines(); lines = !!p }
      if (!p) return
      try {
        const [start,length] = new Uint32Array(ui.memory.buffer,p,2)
        text = decoder.decode(new Uint8Array(ui.memory.buffer,start,length))
      } finally { ui.clearSelectionBytes() }
    } else text = field(id,true)
    if (!text) return
    e.clipboardData.setData('text/plain',text)
    e.preventDefault()
    if (type==='cut') {
      // Backspace also removes a character at each empty caret.
      if (lines || (ui.editorSelectionCount?.(id) ?? 1)>1) key('x',{ctrlKey:true})
      else key('Backspace')
    }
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
    clearMousePress()
    clearTimeout(timer)
    events.abort()
    textDrag?.reset()
    ime.clear()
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
    for (const [name,faces] of Object.entries(options.fonts || {})) {
      for (const face of Array.isArray(faces) ? faces : [faces]) {
        if (view.addFont) view.addFont(name,face)
        else registerFace(ui,copy,name,face)
      }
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
    provideDragText:textDrag?.provide,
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
    focus(selector) { ime.focusRoot(); ui.focusNode(selector?node(selector):0); ime.sync(); invalidate() },
    requestFocus(id) { ime.requestFocus(); ui.focusNode(id); ime.sync(); invalidate() },
    setImeCaret: ime.setImeCaret,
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
    ...markdownImageTools({ui,copy,node,invalidate,disposed:()=>dead}),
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
