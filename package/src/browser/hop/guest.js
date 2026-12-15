// This adapter runs in the guest Worker, never on the UI thread.
export function launch(module) {
  let guest, commands
  function string(ptr) {
    const buffer = guest.memory.buffer
    const length = new DataView(buffer).getUint32(ptr - 4, true)
    if (length > 2048 || length % 2) throw Error('Invalid Hop string')
    return new TextDecoder('utf-16le').decode(
      new Uint8Array(buffer, ptr, length),
    )
  }
  function send(kind, ptr, value) {
    if (commands.length >= 256) throw Error('Too many UI commands in one event')
    commands.push({ kind, name: string(ptr), value })
  }
  let rendering = false
  const hop = {
    submit(ptr, count) {
      if (!rendering || count < 0 || count > 49152 || count % 3 || ptr % 4)
        throw Error('Invalid Thunder submission')
      rendering = false
      const value = new Float32Array(guest.memory.buffer, ptr, count * 7).slice()
      if (!value.every(Number.isFinite)) throw Error('Invalid vertex')
      commands.push({ kind: 'frame', value })
    },
    window: (p) => send('window', p),
    tray: (p) => send('tray', p),
    trayItem: (p, handler) => send('menu', p, { handler: string(handler) }),
    trayCheckbox: (p, handler, checked) =>
      send('menu', p, { handler: string(handler), checked: !!checked }),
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
  return (name, args) => {
    commands = []
    if (typeof guest[name] !== 'function')
      throw Error('Missing exported function: ' + name)
    rendering = name === 'frame' && Array.isArray(args)
    guest[name](...(args || []))
    rendering = false
    return commands
  }
}
