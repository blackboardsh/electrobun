import { trayImports } from './trays.js'
import { windowImports } from './windows.js'
import { systemImports } from './system.js'
import { storageImports } from './storage.js'
// Worker-side snapshot. No host objects, browser globals or network access
// cross the app boundary. The shell owns the virtual clipboard and registry.
export function desktopImports(memory, string, enqueue, snapshot) {
  const encoder = new TextEncoder()
  let clipboard = ''
  let names = []
  let metrics
  let dialogPath = '',
    openedURL = ''
  const shortcuts = new Set()
  const readText = (text, ptr, cap) => {
    const bytes = encoder.encode(text)
    return cap === 0 ? bytes.length : write(bytes, ptr, cap)
  }
  const write = (bytes, ptr, capacity) => {
    if (!bytes || bytes.length > capacity || capacity < 0) return 0
    new Uint8Array(memory(), ptr, bytes.length).set(bytes)
    return bytes.length
  }
  const send = (kind, name, value) => enqueue({ kind, name, value })
  function record(ptr, values) {
    if (!values || ptr < 0 || ptr > memory().byteLength - values.length * 8)
      return 0
    const out = new DataView(memory(), ptr, values.length * 8)
    values.forEach((v, i) => out.setFloat64(i * 8, v, true))
    return 1
  }
  const trays = trayImports(string, send, snapshot, readText, record, () => metrics)
  const system = systemImports(string, send, snapshot, readText, record, () => metrics)
  const timers = new Map()
  let nextId = 0
  function arm(id, delay) {
    return setTimeout(() => self.postMessage({ timerComplete: id }), delay)
  }
  const handles = windowImports(string, enqueue, record, readText, snapshot, memory)
  const methods = {
    ...handles.methods,
    // Only an opted-in virtual desktop can make its own main window inert.
    ...(snapshot.supportsPointerPassthrough === true && {
      pointerPassthrough: enabled => enqueue({ kind: 'pointerPassthrough', value: !!enabled }),
    }),
    scheduleTimer(p, delay, repeat) {
      if (timers.size >= 64 || delay < 0) return 0
      const handler = string(p)
      if (!handler || encoder.encode(handler).length > 256) return 0
      do { nextId = nextId === 2147483647 ? 1 : nextId + 1 } while (timers.has(nextId))
      const ms = Math.max(delay, 10)
      timers.set(nextId, { handler, repeat, ms, timeout: arm(nextId, ms) })
      return nextId
    },
    cancelTimer(id) {
      const timer = timers.get(id)
      if (timer) clearTimeout(timer.timeout)
      timers.delete(id)
    },
    ...trays.methods,
    ...system.methods,
    ...storageImports(memory, string, enqueue, snapshot),
    setApplicationMenu: (p) => send('setApplicationMenu', string(p)),
    showContextMenu: (p) => send('showContextMenu', string(p)),
    showMessageBox: (title, message, buttons, handler) =>
      send('showMessageBox', string(handler), [
        string(title),
        string(message),
        string(buttons),
      ]),
    openFileDialog: (handler, types) =>
      send('openFileDialog', string(handler), string(types)),
    dialogPath: (ptr, cap) => readText(dialogPath, ptr, cap),
    // The lightweight viewer has no webview profile. Never borrow Dash cookies.
    sessionRequest: () => 0,
    buildInfo(field, ptr, cap) {
      const values = ['dev', '', '', '', 'browser', 'wasm32']
      return readText(values[field] || '', ptr, cap)
    },
    installationId: () => 0,
    captureScreenRegion: () => 0,
    dockIcon: () => 0,
    requestQuit: () => send('requestQuit'),
    onQuitRequested: p => send('onQuitRequested', string(p)),
    setExitOnLastWindowClosed: enabled => send('exitOnLastWindow', '', !!enabled),
    sessionResult: () => -1,
    updater: () => 0,
    // Simulated desktops cannot inspect login items or restart the app.
    appLifecycle: () => -1,
    saveAs: () => -1,
    fileDrag: () => -1,
    insights: () => 0,
    onReady: (handler) => send('onReady', string(handler)),
    onReopen: (handler) => send('onReopen', string(handler)),
    onOpenURL: (handler) => send('onOpenURL', string(handler)),
    openedURL: (ptr, cap) => readText(openedURL, ptr, cap),
    windowState: () => metrics?.flags ?? 0,
    clipboardFormats: (ptr, cap) => readText(clipboard instanceof Uint8Array ? 'image' : clipboard ? 'text' : '', ptr, cap),
    clipboardImage(put, ptr, size) {
      if (!put) return clipboard instanceof Uint8Array ? (size ? write(clipboard, ptr, size) : clipboard.length) : 0
      if (size < 8 || size > (16 << 20) || ptr < 0 || ptr > memory().byteLength - size) return 0
      const bytes = new Uint8Array(memory(), ptr, size)
      if (![137,80,78,71,13,10,26,10].every((v,i) => bytes[i] === v)) return 0
      clipboard = bytes.slice()
      send('clipboardWriteImage', '', clipboard)
      return 1
    },
    displays: (ptr, capacity) =>
      capacity > 0 && capacity <= 32 ? record(ptr, metrics?.display) : 0,
    windowFrame: (ptr) => record(ptr, metrics?.window),
    cursorPoint: (ptr) => record(ptr, metrics?.cursor),
    applications: (ptr, cap) =>
      write(encoder.encode(names.join('\n')), ptr, cap),
    asset(p, ptr, cap) {
      const path = string(p)
      if (
        path
          .split('/')
          .some((s) => !s || s.startsWith('.') || /[\\:\0]/.test(s))
      )
        return 0
      const bytes = snapshot.assets?.get(path)
      if (!(bytes instanceof Uint8Array) || bytes.length > 8388608) return 0
      return cap === 0 ? bytes.length : write(bytes, ptr, cap)
    },
    clipboardWriteText(p) {
      clipboard = string(p)
      send('clipboardWriteText', clipboard)
    },
    clipboardReadText: (ptr, cap) => typeof clipboard === 'string' ? write(encoder.encode(clipboard), ptr, cap) : 0,
    clipboardClear() {
      clipboard = ''
      send('clipboardClear')
    },
    openWindow: (p, url) => send('openWindow', string(p), string(url)),
    closeWindow: (p) => send('closeWindow', string(p)),
    shortcut(keys, handler) {
      const key = string(keys).toLowerCase()
      if (shortcuts.size >= 32 && !shortcuts.has(key)) return
      shortcuts.add(key)
      send('shortcut', key, string(handler))
    },
    unregisterShortcut(keys) {
      const key = string(keys).toLowerCase()
      shortcuts.delete(key)
      send('unregisterShortcut', key)
    },
    unregisterAllShortcuts() {
      shortcuts.clear()
      send('unregisterAllShortcuts')
    },
    isShortcutRegistered: (keys) => shortcuts.has(string(keys).toLowerCase()),
    launchApplication: (p) => send('launchApplication', string(p)),
    sampleColor: (p) => send('sampleColor', string(p)),
    notify: (title, body) => send('notify', string(title), string(body)),
    setTitle: (p) => send('setTitle', string(p)),
    fullscreen: (enabled) => send('fullscreen', undefined, !!enabled),
    move: (x, y) => send('move', undefined, [x, y]),
    resize: (w, h) => {
      if (w < 64 || h < 64 || w > 8192 || h > 8192)
        throw Error('Invalid window size')
      send('resize', undefined, [w, h])
    },
  }
  for (const action of [
    'quit',
    'show',
    'hide',
    'minimize',
    'maximize',
    'restore',
    'focus',
    'center',
  ])
    methods[action] = () => send(action)
  return {
    methods,
    hasTray: trays.has,
    takeTimer(id) {
      const timer = timers.get(id)
      if (!timer) return
      if (timer.repeat) timer.timeout = arm(id, timer.ms)
      else timers.delete(id)
      return timer.handler
    },
    sync(state) {
      trays.sync(state)
      if (!state) return
      system.sync(state)
      metrics = state.metrics
      handles.sync(state.handles)
      if (state.dialogPath !== undefined) dialogPath = state.dialogPath
      if (state.openedURL !== undefined) openedURL = state.openedURL
      if (state.clipboard !== undefined) clipboard = state.clipboard
      if (state.names !== undefined) names = state.names
    },
  }
}
