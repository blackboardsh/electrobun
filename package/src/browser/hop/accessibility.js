// Keep this order in sync with ui-core/src/a11y.zig. No app markup, IDs or
// event handlers are inserted into the host document.
const roles = ('group button link checkbox radio textbox textbox text heading img list listitem slider progressbar ' +
  'combobox tab tablist dialog menu menuitem switch table row cell toolbar navigation main form separator status alert').split(' ')
const decoder = new TextDecoder()
let surfaceId = 0
// Only retain numeric metadata on the mirror. Never cache a second copy
// of app text, source buffers or credentials.
const previous = Symbol('semantic state')
const protectedField = 1 << 11

function attr(el, name, value) {
  if (value == null || value === '') {
    if (el.hasAttribute(name)) el.removeAttribute(name)
  } else if (el.getAttribute(name) !== String(value)) el.setAttribute(name, value)
}

export function accessibility(root, ui, copy, repaint, fail, tabPanels) {
  if (!ui.semantics) return
  const prefix = 'ebui-' + (++surfaceId) + '-'
  const mirror = document.createElement('div')
  mirror.style.cssText = 'position:absolute;inset:0;overflow:hidden;pointer-events:none;opacity:0'
  root.append(mirror)
  root.setAttribute('role', 'group')
  for (const canvas of root.querySelectorAll(':scope > canvas')) canvas.setAttribute('aria-hidden', 'true')
  let elements = new Map()
  const priorTabStops = tabPanels && new Map()
  let focusedControl = 0
  function restoreControlFocus() {
    // A pointer press focuses the surface first. Re-selecting the same tab
    // (or returning to it within a frame) can leave the semantic bytes
    // unchanged. Only move focus if the surface and guest still agree.
    if (focusedControl && document.activeElement === root && ui.focusedNode() === focusedControl)
      elements.get(focusedControl)?.focus({preventScroll:true})
  }
  // Horizontal, automatic activation. Scope navigation to the current
  // list, excluding disabled tabs and any nested lists.
  function navigate(el, key) {
    const list = el.closest('[role=tablist]')
    if (!list) return
    const tabs = [...list.querySelectorAll('[role=tab][aria-controls][tabindex]')]
      .filter(tab => tab.closest('[role=tablist]') === list)
    const i = tabs.indexOf(el)
    if (i < 0) return
    const index = key === 'Home' ? 0 : key === 'End' ? tabs.length-1 :
      (i + (key === 'ArrowRight' ? 1 : -1) + tabs.length) % tabs.length
    if (tabs[index] !== el) {
      // A following Tab or Shift+Tab can arrive before the next frame.
      for (const tab of tabs) {
        const stop = tab === tabs[index] ? 0 : -1
        if (tab.tabIndex === stop) continue
        if (!priorTabStops.has(tab)) priorTabStops.set(tab, tab.tabIndex)
        tab.tabIndex = stop
      }
      tabs[index].click()
    }
  }
  function create(id, kind) {
    const role = roles[kind]
    const field = role === 'textbox'
    const el = document.createElement(field ? kind === 6 ? 'textarea' : 'input' : 'div')
    const panel = role === 'tab' && tabPanels?.get(id)
    const hostControl = panel || (tabPanels && role === 'button')
    el.id = panel ? panel.id : prefix + id
    if (panel) attr(el, 'aria-controls', panel.controls)
    if (field) {
      el.tabIndex = -1
      el.autocomplete = 'off'
    } else if (role !== 'text') el.setAttribute('role', role)
    function act(action, value = '') {
      if (elements.get(id) !== el || el.getAttribute('aria-disabled') === 'true') return
      try {
        ui.semanticAction(id, action, ...(value ? copy(value) : [0, 0]))
        repaint()
      } catch (error) { fail(error) }
    }
    el.onfocus = () => {
      if (!hostControl || ui.focusedNode() !== id) act(1)
    }
    if (hostControl) el.onblur = () => {
      if (elements.get(id) === el && ui.focusedNode() === id) {
        ui.focusNode(0)
        repaint()
      }
    }
    el.onclick = event => {
      event.stopPropagation()
      if (hostControl && !el.hasAttribute('aria-disabled')) el.focus({preventScroll:true})
      if (!field && (el.hasAttribute('tabindex') || role === 'button')) act(0)
      else if (field) el.focus({ preventScroll: true })
    }
    if (field) el.oninput = () => { if (!el.readOnly) act(4, el.value) }
    el.onkeydown = event => {
      if (tabPanels && event.target !== el) return
      if (hostControl) {
        // Let Tab / Shift+Tab leave the strip through the host's normal
        // focus order. Pointer input still goes exclusively to the canvas.
        if (event.isComposing || event.altKey || event.ctrlKey || event.metaKey) return
        if (panel && ['ArrowLeft','ArrowRight','Home','End'].includes(event.key)) {
          event.preventDefault()
          event.stopPropagation()
          navigate(el, event.key)
          return
        }
        if (event.key !== 'Enter' && event.key !== ' ') return
        event.stopPropagation()
      }
      if (field && event.key !== 'Tab') return
      if (event.key === 'Tab') {
        event.preventDefault()
        root.focus({preventScroll:true})
        ui.input(4, +event.shiftKey)
        repaint()
      } else if (event.key === 'Enter' || event.key === ' ') {
        event.preventDefault()
        act(0)
      } else if (event.key.startsWith('Arrow') || ['Home','End','PageUp','PageDown'].includes(event.key)) {
        event.preventDefault()
        ui.editKey(...copy(event.key), false, false, false)
        repaint()
      }
    }
    return el
  }
  function update() {
    const ptr = ui.semantics()
    if (priorTabStops?.size) {
      // Navigation may have moved the tab stop several times since paint.
      // An unchanged snapshot still owns the original tab order. A new
      // snapshot sets all tab stops below, including any disabled tabs.
      if (!ptr) for (const [tab, stop] of priorTabStops) tab.tabIndex = stop
      priorTabStops.clear()
    }
    if (!ptr) return restoreControlFocus()
    const data = new DataView(ui.memory.buffer)
    let off = ptr
    function uint() { off += 4; return data.getUint32(off - 4, true) }
    function float() { off += 4; return data.getFloat32(off - 4, true) }
    function string() {
      const length = uint()
      if (!length) return ''
      off += length
      return decoder.decode(new Uint8Array(data.buffer, off - length, length))
    }
    const next = new Map(), parents = [], count = uint()
    const rootParent = { el: mirror, x: 0, y: 0 }
    let active
    focusedControl = 0
    const lists = tabPanels && new Map()
    for (let i = 0; i < count; i++) {
      const id = uint(), parent = parents[uint()] ?? rootParent
      const kind = data.getUint8(off++), role = roles[kind], level = data.getUint8(off++)
      const bits = data.getUint16(off, true)
      off += 2
      const x = float(), y = float(), w = float(), h = float()
      const min = float(), max = float(), now = float()
      const name = string(), value = string(), desc = string()
      let el = elements.get(id)
      let state = el?.[previous]
      if (state?.kind !== kind) {
        el?.remove()
        el = create(id, kind)
        el.dataset.kind = kind
        state = el[previous] = {kind}
      }
      next.set(id, el)
      parents.push({ el, x, y })
      // Match reading order when dynamic siblings appear before existing ones.
      const before = parent.last ? parent.last.nextSibling : parent.el.firstChild
      if (before !== el) parent.el.insertBefore(el, before)
      parent.last = el
      // A changed row delivers a complete snapshot. Compare parent-relative
      // geometry before formatting CSS or touching unchanged DOM attributes.
      const left = x - parent.x, top = y - parent.y
      if (state.left !== left || state.top !== top || state.w !== w || state.h !== h) {
        attr(el, 'style', 'position:absolute;pointer-events:none;box-sizing:border-box;padding:0;border:0;margin:0;left:' +
          left + 'px;top:' + top + 'px;width:' + w + 'px;height:' + h + 'px')
        state.left = left
        state.top = top
        state.w = w
        state.h = h
      }
      if (role === 'text') {
        if (el.textContent !== name) el.textContent = name
        continue
      }
      if (bits & 1) active = el.id
      attr(el, 'aria-label', name)
      attr(el, 'aria-description', desc)
      if (state.level !== level) {
        attr(el, 'aria-level', level || null)
        state.level = level
      }
      const old = state.bits
      if (old !== bits) {
        state.bits = bits
        attr(el, 'aria-disabled', bits & 2 ? true : null)
        attr(el, 'aria-expanded', bits & 48 ? !!(bits & 16) : role === 'combobox' ? false : null)
        attr(el, 'aria-required', bits & 128 ? true : null)
        attr(el, 'aria-readonly', bits & 256 ? true : null)
        if (role === 'checkbox' || role === 'radio' || role === 'switch')
          attr(el, 'aria-checked', bits & 8 ? 'mixed' : !!(bits & 4))
        if (role === 'button') attr(el, 'aria-pressed', bits & 1024 ? (bits & 8 ? 'mixed' : !!(bits & 4)) : null)
        if (role === 'tab') attr(el, 'aria-selected', !!(bits & 64))
      }
      if (tabPanels && (role === 'button' || (role === 'tab' && tabPanels.has(id)))) {
        if (bits & 2 || !(bits & 512)) attr(el, 'tabindex', null)
        else {
          if (bits & 1) focusedControl = id
          if (role === 'button') attr(el, 'tabindex', 0)
          else {
            const list = el.closest('[role=tablist]')
            // Select one tab stop per list, falling back to its first
            // enabled tab if the selected one is hidden or disabled.
            if (!lists.has(list)) lists.set(list, {tabs:[]})
            const group = lists.get(list)
            group.tabs.push(el)
            if (bits & 64) group.selected = el
          }
        }
      } else if (old !== bits) attr(el, 'tabindex', bits & 512 || role === 'textbox' ? -1 : null)
      if (role === 'slider' || role === 'progressbar') {
        attr(el, 'aria-valuemin', min)
        attr(el, 'aria-valuemax', max)
        attr(el, 'aria-valuenow', now)
        attr(el, 'aria-valuetext', value)
      }
      if (role === 'textbox') {
        const secure = !!(bits & protectedField) || (kind === 5 && ui.isPassword(id))
        if (old !== bits) {
          if (el.disabled !== !!(bits & 2)) el.disabled = !!(bits & 2)
          if (el.readOnly !== !!(bits & 256)) el.readOnly = !!(bits & 256)
        }
        if (kind === 5) {
          const type = secure ? 'password' : 'text'
          if (el.type !== type) {
            el.value = ''
            el.type = type
          }
        }
        if (secure && old !== undefined && !(old & protectedField) && (bits & protectedField)) el.value = ''
        if (!secure && el.value !== value) el.value = value
      }
    }
    for (const [id, el] of elements) if (!next.has(id)) el.remove()
    elements = next
    attr(root, 'aria-activedescendant', active)
    if (lists) for (const {tabs, selected = tabs[0]} of lists.values()) {
      for (const tab of tabs) attr(tab, 'tabindex', tab === selected ? 0 : -1)
    }
    restoreControlFocus()
  }
  return { update, dispose: () => { priorTabStops?.clear(); elements.clear(); mirror.remove() } }
}
