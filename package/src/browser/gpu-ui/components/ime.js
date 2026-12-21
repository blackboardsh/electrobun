// The native input exists only while this surface owns keyboard focus. It
// holds the IME's marked text, never a copy of the document or selection.
// Replacing it on a field change fences delayed composition and input events.
const writable = 1, privateField = 2, terminal = 4
const insertion = new Set(['insertText','insertReplacementText','insertFromDictation','insertDictation'])
const lineBreak = type => type === 'insertParagraph' || type === 'insertLineBreak'
const format = new TextEncoder().encode('format')

// Option+Shift+F may report a printable symbol on macOS. Route the
// physical chord only on writable fields that explicitly bind Format.
export function editorFormatShortcut(ui, id, e) {
  if (!e.altKey || !e.shiftKey || e.ctrlKey || e.metaKey || e.isComposing ||
      e.getModifierState?.('AltGraph') || (e.code ? e.code !== 'KeyF' : e.key.toLowerCase() !== 'f') ||
      !ui.patchBinding || ui.textInputFlags?.(id) !== writable) return false
  const ptr = ui.alloc(format.length)
  if (!ptr) return false
  new Uint8Array(ui.memory.buffer,ptr,format.length).set(format)
  return !!ui.patchBinding(id,ptr,format.length)
}

export function mountIme(root, ui, commit, textInput) {
  let input, owner, flags, composing = false, transferring = false, echo
  let cursor, held, echoData, width = 1
  const active = () => root.getRootNode().activeElement
  const owns = target => target === root || (!!input && target === input)
  const current = el => el === input && active() === el && ui.focusedNode() === owner && ui.textInputFlags(owner) === flags
  const secret = id => ui.textInputFlags ? !!(ui.textInputFlags(id) & privateField) : ui.isPassword(id)
  function focus(el) {
    transferring = true
    try { el.focus({preventScroll:true}) } finally { transferring = false }
  }
  function clear() {
    clearTimeout(echo)
    held = echo = echoData = undefined
    composing = false
    width = 1
    if (input) {
      const old = input
      input = undefined
      old.value = ''
      old.remove()
    }
  }
  function position() {
    let rect = flags & terminal && cursor?.id === owner && cursor.rect
    if (!rect) {
      const p = ui.imeRect?.() || ui.viewBounds(owner)
      if (!p) return
      rect = new Float32Array(ui.memory.buffer,p,4)
    }
    const [x,y,,height] = rect
    const h = Math.min(48,Math.max(16,height))
    input.style.left = Math.max(0,Math.min(x,root.clientWidth-width))+'px'
    input.style.top = Math.max(0,Math.min(y,root.clientHeight-h))+'px'
    input.style.height = h+'px'
    input.style.lineHeight = h+'px'
    input.style.width = width+'px'
  }
  function attach(id, mode) {
    owner = id
    flags = mode
    // A single-line input can replace line breaks with spaces even before
    // beforeinput fires. Secrets must always keep a masked native control.
    const multiline = mode === writable && ui.isMultilineText?.(id)
    const el = input = document.createElement(multiline ? 'textarea' : 'input')
    if (multiline) {
      el.rows = 1
      el.wrap = 'off'
    } else el.type = mode & privateField ? 'password' : 'text'
    el.tabIndex = -1
    el.autocomplete = 'off'
    el.autocapitalize = 'off'
    el.spellcheck = false
    el.setAttribute('autocorrect','off')
    el.setAttribute('aria-label',root.getAttribute('aria-label'))
    el.style.cssText = 'position:absolute;left:0;top:0;padding:0;margin:0;border:0;outline:0;resize:none;overflow:hidden;box-sizing:border-box;min-width:0;min-height:0;width:1px;height:16px;font:16px sans-serif;pointer-events:none;opacity:0;z-index:1'
    // Only the engine's redacted events can propagate out of a private field.
    if (mode & privateField) {
      for (const type of ['beforeinput','input','compositionstart','compositionupdate','compositionend'])
        el.addEventListener(type,e=>e.stopPropagation())
    }
    function deliver(text,committed=false) {
      el.value = ''
      if (!text || !current(el)) return
      if (mode & terminal && textInput(text)) return
      if (mode & writable) commit(multiline ? text.replace(/\r\n?/g,'\n') : text,committed)
    }
    el.addEventListener('compositionstart',()=>{
      if (!current(el)) return
      composing = true
    })
    el.addEventListener('compositionupdate',e=>{
      if (!composing || !current(el) || mode & privateField) return
      width = Math.max(1,Math.min(root.clientWidth,16*((e.data?.length || 0)+1)))
      position()
      el.style.opacity = e.data ? '1' : '0'
    })
    el.addEventListener('compositionend',e=>{
      if (el !== input || !composing) return
      composing = false
      el.style.opacity = '0'
      width = 1
      el.style.width = '1px'
      // Some engines follow compositionend with an ordinary insertText.
      // Suppress only the echo, without retaining a private field's text.
      const data = e.data ?? el.value
      clearTimeout(echo)
      echoData = mode & privateField ? undefined : data
      echo = setTimeout(()=>{ echo = echoData = undefined },0)
      deliver(data,true)
    })
    const duplicate = data => echo && (echoData === undefined || echoData === data)
    el.addEventListener('beforeinput',e=>{
      if (el !== input || e.defaultPrevented || !e.cancelable || composing || e.isComposing) return
      // For single-line fields keep the platform's normal text filtering,
      // but accept explicit replacement or dictation requests directly.
      if (!multiline && (!(mode & writable) || e.inputType === 'insertText' || !insertion.has(e.inputType))) return
      // WebKit and Chromium both split one multiline insert into several
      // input events. Consume the intact payload once for one undo step.
      const data = lineBreak(e.inputType) ? '\n' : insertion.has(e.inputType) ? e.data : null
      if (data == null) return
      e.preventDefault()
      if (!duplicate(data)) deliver(data,e.inputType!=='insertText')
    })
    el.addEventListener('input',e=>{
      if (el !== input || composing) return
      // Paste, cut and drop have their own routes. Keyboard layouts, emoji
      // pickers and dictation can insert text without a printable keydown.
      // Non-cancelable native inserts put the complete insertion in the
      // textarea value before dispatching any individual line events.
      const newline = multiline && lineBreak(e.inputType)
      const data = multiline && e.isTrusted ? el.value : newline ? '\n' : e.data ?? el.value
      if (!e.isComposing && !duplicate(data) && (!e.inputType || insertion.has(e.inputType) || newline)) deliver(data,!!e.inputType && e.inputType!=='insertText')
      else el.value = ''
    })
    root.append(el)
  }
  function sync() {
    if (!ui.textInputFlags || transferring || !owns(active())) return
    const id = ui.focusedNode()
    const mode = id && ui.textInputFlags(id)
    if (input && (id !== owner || mode !== flags)) {
      if (active() === input) focus(root)
      clear()
    }
    if (!(mode & writable) && !(mode & terminal && textInput)) return
    if (!input) attach(id,mode)
    position()
    const label = root.getAttribute('aria-activedescendant')
    if (input.getAttribute('aria-labelledby') !== label) {
      if (label) input.setAttribute('aria-labelledby',label)
      else input.removeAttribute('aria-labelledby')
    }
    if (active() === root) focus(input)
  }
  function skipKey(e) {
    if (!owns(e.target)) return true
    if (e.target === input && flags & privateField) e.stopPropagation()
    const code = e.code || e.key
    if (e.type === 'keyup' && held && held === code) {
      held = undefined
      return true
    }
    if (e.isComposing || composing || e.keyCode === 229 ||
        ['Dead','Process','Unidentified','AltGraph'].includes(e.key)) {
      // The keyup for a candidate-confirming Enter can arrive after the end
      // of composition with isComposing already false.
      if (e.type === 'keydown') held = code
      return true
    }
    if (e.type === 'keydown') {
      clearTimeout(echo)
      held = echo = echoData = undefined
    }
    if (e.target !== input) return false
    if (!current(input)) return true
    if (editorFormatShortcut(ui,owner,e)) return false
    // Let the platform decide the actual glyph. AltGr is also reported as
    // Ctrl+Alt on Windows. Option on macOS can produce dead keys and symbols.
    if ([...e.key].length !== 1) return /[^\x00-\x7f]/.test(e.key)
    return !e.metaKey && ((e.getModifierState?.('AltGraph') ?? (e.altKey && e.ctrlKey)) ||
      (e.altKey && !e.ctrlKey && /Mac/.test(navigator.platform)))
  }
  return {
    sync, skipKey, secret, clear,
    focusRoot() {
      if (!owns(active()) || composing) focus(root)
      if (composing) clear()
    },
    requestFocus() {
      // A queued request may activate an idle page. Never cross into a
      // sibling surface, host field, iframe, or a hidden document.
      const doc = root.ownerDocument || document
      if (owns(active()) || root.isConnected === false || !root.clientWidth || !root.clientHeight ||
          doc.hidden || doc.hasFocus?.() === false) return
      const target = doc.activeElement
      if (!target || target === doc.body || target === doc.documentElement) focus(root)
    },
    active() { return !!input && active() === input },
    acceptsDrop(id) { return !composing && ui.textInputFlags(id) === writable },
    clipboard(e) {
      if (e.target === root) return active() === root
      if (e.target !== input) return false
      e.preventDefault()
      return current(input)
    },
    leaves(e) { return !transferring && owns(e.target) && !owns(e.relatedTarget) },
    setImeCaret(id,rect) { cursor = rect ? {id,rect} : undefined },
  }
}
