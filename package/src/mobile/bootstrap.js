// Inlined alongside the browser runtime so both mobile hosts can stay offline.
async function bootMobile({ wasm, files, assets }) {
  const bytes = value => Uint8Array.from(atob(value), c => c.charCodeAt(0))
  function fault(error) {
    console.error(error)
    document.body.textContent = 'Spark failed to start. ' + error.message
  }
  try {
    const runtime = await loadRuntime(key => new Response(assets[key] ? bytes(assets[key]) : ''))
    runtime.workerType = 'classic'
    const bridge = window.electrobunMobile
    const compiled = await WebAssembly.compile(bytes(wasm))
    runtime.desktop = () => ({
      snapshot: {files: bridge.snapshot()},
      state: () => ({}),
      dispatch({kind, name, value}) {
        if (kind === 'file' && !bridge.persist(name, value)) throw Error('Could not save file')
        if (kind === 'openExternal' && name.startsWith('spark-share:'))
          bridge.shareText(name.slice('spark-share:'.length))
      },
      dispose() {},
    })
    runtime.mobileInput = mobileInput
    const run = prepare(runtime, compiled, files, fault)
    await run.ready
    run.root.setAttribute('aria-label', run.title)
    document.body.append(run.root)
    for (const [event, name] of [['suspend', 'onSuspend'], ['resume', 'onResume']]) {
      if (WebAssembly.Module.exports(compiled).some(e => e.kind === 'function' && e.name === name))
        window.addEventListener('spark:' + event, () => run.invoke(name))
    }
    run.attach()
    requestAnimationFrame(() => {
      window.__electrobunMobileReady = true
      console.info('Spark ready')
    })
  } catch (error) {
    fault(error)
  }
}

// Let the OS handle IME composition. GPU UI still owns focus, the caret and
// the actual text. A sentinel lets Backspace work at the start of the proxy.
function mobileInput(root, ui, copy, repaint, fail) {
  const field = document.createElement('textarea')
  field.setAttribute('aria-label', 'Text input')
  field.autocomplete = 'off'
  field.setAttribute('autocorrect', 'off')
  field.autocapitalize = 'off'
  field.spellcheck = false
  field.tabIndex = -1
  field.style.cssText = 'position:absolute;left:0;top:0;width:1px;height:1px;opacity:0;pointer-events:none;font-size:16px'
  root.append(field)
  // A touch can synthesize mousedown *after* pointerup. Its default action
  // would move focus back to the canvas and immediately dismiss the IME.
  root.addEventListener('mousedown', event => {
    if (active()) event.preventDefault()
  })
  function reset() {
    field.value = '\u200b'
    field.setSelectionRange(1, 1)
  }
  function send(text, printable) {
    try {
      ui.editKey(...copy(text), false, false, printable)
      reset()
      repaint()
    } catch (error) { fail(error) }
  }
  field.addEventListener('input', event => {
    if (event.isComposing) return
    if (field.value === '') return send('Backspace', false)
    const text = field.value.replace(/^\u200b/, '')
    if (text) send(text === '\n' ? 'Enter' : text, text !== '\n')
  })
  field.addEventListener('compositionend', () => {
    if (field.value.length > 1) send(field.value.slice(1), true)
  })
  const active = () => document.activeElement === field
  return {
    active,
    sync() {
      // A non-editing key checks whether GPU UI focused an editable control.
      if (ui.editKey(...copy('Shift'), false, false, false)) {
        if (!active()) {
          reset()
          field.focus({preventScroll:true})
        }
      } else if (active()) field.blur()
    },
  }
}
