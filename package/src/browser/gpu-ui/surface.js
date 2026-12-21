// Browser adapter for Electrobun UI. Guest Wasm never sees this memory.
import { systemGlyphs } from './system-glyphs.js'

export function surface(module, font, dispatch, upload) {
  let ui
  const memory = () => ui.memory.buffer
  // No filesystem, environment, clocks or network are granted to ui-core.
  const wasi = Object.create(null)
  for (const { module: ns, name } of WebAssembly.Module.imports(module)) {
    if (ns === 'wasi_snapshot_preview1') wasi[name] = () => 76 // NOTCAPABLE
  }
  wasi.fd_prestat_get = () => 8 // BADF, no preopened directories
  wasi.random_get = (p, n) => {
    crypto.getRandomValues(new Uint8Array(memory(), p, n))
    return 0
  }
  wasi.environ_sizes_get = (a, b) => {
    const view = new DataView(memory())
    for (const p of [a, b]) view.setUint32(p, 0, true)
    return 0
  }
  wasi.environ_get = () => 0
  wasi.proc_exit = () => {
    throw Error('GPU UI stopped')
  }
  ui = new WebAssembly.Instance(module, {
    wasi_snapshot_preview1: wasi,
    surface: {
      dispatch,
      systemGlyph: systemGlyphs(memory),
      upload(kind, x, y, w, h, p) {
        upload(
          kind,
          x,
          y,
          w,
          h,
          new Uint8Array(memory(), p, w * h * (kind ? 4 : 1)),
        )
      },
    },
  }).exports
  function copy(value) {
    const bytes =
      typeof value === 'string' ? new TextEncoder().encode(value) : value
    const ptr = ui.alloc(Math.max(bytes.length, 1))
    if (!ptr) throw Error('GPU UI ran out of memory')
    new Uint8Array(memory(), ptr, bytes.length).set(bytes)
    return [ptr, bytes.length]
  }
  ui._initialize()
  if (!ui.init(...copy(font))) throw Error('Could not initialize GPU UI')
  if (globalThis.document?.createElement) ui.enableSystemGlyphs?.()
  return { ui, copy }
}
