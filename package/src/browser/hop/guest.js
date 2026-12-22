import { createIntlImports } from "../gpu-ui/intl.js"
import { socketImports } from './sockets.js'
import { networkImports } from './network.js'
import { desktopImports } from './desktop.js'
import { encoder } from './passes.js'
import { retained } from './indexed.js'

// This adapter runs in the guest Worker, never on the UI thread.
export function launch(module, snapshot) {
  let guest, commands, fields
  function string(ptr) {
    const buffer = guest.memory.buffer
    const length = new DataView(buffer).getUint32(ptr - 4, true)
    if (length > 8192 || length % 2) throw Error('Invalid Hop string')
    return new TextDecoder('utf-16le').decode(
      new Uint8Array(buffer, ptr, length),
    )
  }
  function enqueue(command) {
    if (commands.length >= 256) throw Error('Too many UI commands in one event')
    commands.push(command)
  }
  function send(kind, ptr, value) {
    enqueue({ kind, name: string(ptr), value })
  }
  let rendering = false, keys = 0
  const pointer = new Float32Array(10)
  const pointerBits = new Int32Array(pointer.buffer)
  const scenes = new Map()
  const gpu = retained(() => guest.memory.buffer, () => rendering)
  function createScene() {
    const encode = encoder(() => guest.memory.buffer, value => {
      rendering = false
      enqueue({ kind: 'frame', value })
    })
    return { encode }
  }
  const primary = createScene()
  let scene = primary
  const desktop = snapshot && desktopImports(() => guest.memory.buffer, string, enqueue, snapshot)
  const hop = {
    ...createIntlImports(() => guest.memory.buffer),
    ...desktop?.methods,
    ...(desktop && socketImports),
    ...(desktop && networkImports(() => guest.memory.buffer, string,
      (handler, id) => self.postMessage({ httpComplete: { handler, id } }))),
    pass(...args) {
      if (!rendering) throw Error('Thunder passes require a frame')
      scene.encode(...args)
    },
    input: channel => channel === 2 ? keys : pointerBits[channel] ?? 0,
    rayCreate: () => 0,
    rayCommand: () => 0,
    resource: gpu.resource,
    indexed(...args) {
      const value = gpu.indexed(...args)
      rendering = false
      enqueue({ kind: 'frame', value })
    },
    submit(ptr, count) {
      if (!rendering || count < 0 || count > 49152 || count % 3 || ptr % 4)
        throw Error('Invalid Thunder submission')
      rendering = false
      const value = new Float32Array(guest.memory.buffer, ptr, count * 7).slice()
      if (!value.every(Number.isFinite)) throw Error('Invalid vertex')
      enqueue({ kind: 'frame', value })
    },
    readValue(p, dest, capacity) {
      const bytes = fields?.get(string(p))
      if (!bytes || bytes.length > capacity) return 0
      new Uint8Array(guest.memory.buffer, dest, bytes.length).set(bytes)
      return bytes.length
    },
    setValue(p, value) {
      const text = string(value)
      fields?.set(string(p), new TextEncoder().encode(text))
      send('setValue', p, text)
    },
    navigate: (p) => send('navigate', p),
    back: () => enqueue({kind:'back'}),
    forward: () => enqueue({kind:'forward'}),
    reload: () => enqueue({kind:'reload'}),
    transparent: enabled => enqueue({ kind: 'transparent', value: !!enabled }),
    alwaysOnTop: enabled => enqueue({ kind: 'alwaysOnTop', value: !!enabled }),
    size: (w, h) => {
      if (!(w >= 64 && w <= 8192 && h >= 64 && h <= 8192)) throw Error('Invalid window size')
      enqueue({ kind: 'size', value: [w, h] })
    },
    openExternal: p => send('openExternal', p),
    window: (p) => send('window', p),
    tray: (p) => send('tray', p),
    trayItem: (p, handler) => send('menu', p, { handler: string(handler) }),
    trayCheckbox: (p, handler, checked) =>
      send('menu', p, { handler: string(handler), checked: !!checked }),
    text: (p, value) => send('signal', p, string(value)),
    signal: (p, value) => send('signal', p, value),
  }
  for (const i of WebAssembly.Module.imports(module)) {
    if (
      i.kind === 'function' &&
      ((i.module === 'hop' && Object.hasOwn(hop, i.name)) ||
        (i.module === 'env' && i.name === 'abort'))
    )
      continue
    throw Error('Unsupported import: ' + i.module + '.' + i.name)
  }
  guest = new WebAssembly.Instance(module, {
    hop,
    env: {
      abort(_, __, line) {
        throw Error('Hop aborted at line ' + line)
      },
    },
  }).exports
  function invoke(name, args, inputs, state, child = 0) {
    if (child && name === 'frame' && !scenes.has(child)) scenes.set(child, createScene())
    scene = scenes.get(child) ?? primary
    if (desktop && name === '@timer') {
      name = desktop.takeTimer(args[0])
      if (!name) return []
      args = undefined
    }
    // A queued click may outlive the tray that produced it.
    if (state?.trayEvent && !desktop?.hasTray(state.trayEvent.id)) return []
    desktop?.sync(state)
    fields = inputs
    commands = []
    if (typeof guest[name] !== 'function')
      throw Error('Missing exported function: ' + name)
    rendering = name === 'frame' && Array.isArray(args)
    if (rendering) {
      pointer[0] = args[5] ?? 0
      pointer[1] = args[6] ?? 0
      pointer[3] = args[8] ?? 0
      pointer[4] = args[9] ?? 0
      pointer[5] = args[10] ?? 0
      pointer[6] = args[11] ?? 0
      pointer[7] = args[12] ?? 0
      pointer[8] = args[13] ?? 0
      pointer[9] = args[14] ?? 0
      keys = args[7] ?? 0
    }
    guest[name](...(args || []))
    rendering = false
    gpu.flushReleases(commands)
    return commands
  }
  invoke.releaseScene = id => scenes.delete(id)
  return invoke
}
