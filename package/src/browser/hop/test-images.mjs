import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from './compiler.js'
import { launch } from './guest.js'

const sdk = readFileSync(new URL('../../sdks/hop/index.ts', import.meta.url), 'utf8')
const module = await WebAssembly.compile(await compile(`
import { NativeImage, ImageStatus, Tray } from "electrobun"

export function test(): bool {
  const bytes = new Uint8Array(10)
  bytes.set([0, 1, 2, 3, 4, 5, 6, 7, 8, 9])
  const source = NativeImage.fromRGBA(bytes.subarray(1, 9), 2, 1, 2000)
  const info = source.info()
  if (source.status || !info || info.width != 2 || info.height != 1 || info.scale != 2000) return false
  const crop = source.crop(1, 0, 1, 1)
  const icon = crop.resize(32, 32)
  const tray = new Tray("mock")
  if (source.close() || source.close() != ImageStatus.Closed || source.info() != null) return false
  if (crop.close() || icon.setTrayImage(tray) || icon.writeClipboard() != ImageStatus.Unavailable || icon.close()) return false
  const missing = NativeImage.decode(bytes, 64)
  return missing.status == ImageStatus.Unavailable && missing.info() == null
    && missing.resize(4, 4).status == ImageStatus.Unavailable && missing.writeClipboard() == ImageStatus.Unavailable
}
`, sdk, undefined, { native: true }))
assert.throws(() => launch(module, { assets: new Map() }), /Unsupported import: hop\.nativeImage/)
const calls = []
const instance = await WebAssembly.instantiate(module, {
  env: { abort() { throw Error('unexpected guest abort') } },
  hop: {
    createTray: () => 23,
    nativeImage(op, id, x, y, w, h) {
      const mem = instance.exports.memory.buffer
      if (op === 0) assert.deepEqual([...new Uint8Array(mem, id, x)], [1, 2, 3, 4, 5, 6, 7, 8])
      if (op === 4) new Int32Array(mem, x, 3).set([2, 1, 2000])
      calls.push([op, op <= 1 ? null : id, op === 4 ? null : x, y, w, h])
      return [11, -1, 13, 12, 0, 0, -1, 0][op]
    },
  },
})
assert.ok(instance.exports.test())
assert.deepEqual(calls, [
  [0, null, 8, 2000, 2, 1], [4, 11, null, 0, 0, 0], [3, 11, 1, 0, 1, 1],
  [2, 12, 0, 0, 32, 32], [7, 11, 0, 0, 0, 0], [7, 12, 0, 0, 0, 0],
  [5, 13, 23, 0, 0, 0], [6, 13, 0, 0, 0, 0], [7, 13, 0, 0, 0, 0], [1, null, 10, 64, 1000, 0],
])
console.log('Spark scoped image handles passed')
