import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from './compiler.js'
import { launch } from './guest.js'

const sdk = readFileSync(new URL('../../sdks/hop/index.ts', import.meta.url), 'utf8')
const module = await WebAssembly.compile(await compile(`
import { NativeImage, ImageFormat, ImageStatus, Tray } from "electrobun"

export function test(): bool {
  const bytes = new Uint8Array(10)
  bytes.set([0, 1, 2, 3, 4, 5, 6, 7, 8, 9])
  const source = NativeImage.fromRGBA(bytes.subarray(1, 9), 2, 1, 2000)
  const info = source.info()
  if (source.status || !info || info.width != 2 || info.height != 1 || info.scale != 2000) return false
  const crop = source.crop(1, 0, 1, 1)
  const icon = crop.resize(32, 32)
  const variant = source.withScale(1000)
  if (variant.status || source.withScale(0).status != ImageStatus.InvalidArgument) return false
  const tray = new Tray("mock")
  if (source.close() || source.close() != ImageStatus.Closed || source.info() != null) return false
  if (source.withScale(1000).status != ImageStatus.Closed || source.copyTo(bytes, ImageFormat.PNG) != ImageStatus.Closed) return false
  const out = bytes.subarray(2, 8)
  if (variant.copyTo(out.subarray(0, 0), ImageFormat.RGBA) != ImageStatus.InvalidArgument) return false
  if (variant.copyTo(out.subarray(0, 3), ImageFormat.RGBA) != ImageStatus.BufferTooSmall || out[0] != 2) return false
  if (variant.copyTo(out, ImageFormat.RGBA) != 4 || out[0] != 42 || out[3] != 255) return false
  if (variant.copyTo(out, ImageFormat.PNG) != 4 || out[0] != 137 || out[3] != 71) return false
  if (variant.copyTo(out, ImageFormat.JPEG) != 2 || out[0] != 255 || out[1] != 216) return false
  if (variant.copyTo(out, ImageFormat.JPEG, 75) != ImageStatus.Unavailable || out[0] != 255) return false
  if (bytes[1] != 1 || bytes[6] != 6 || bytes[8] != 8 || variant.close()) return false
  if (crop.close() || icon.setTrayImage(tray) || icon.writeClipboard() != ImageStatus.Unavailable || icon.close()) return false
  const missing = NativeImage.decode(bytes, 64)
  return missing.status == ImageStatus.Unavailable && missing.info() == null
    && missing.withScale(1000).status == ImageStatus.Unavailable && missing.copyTo(out, ImageFormat.PNG) == ImageStatus.Unavailable
    && missing.resize(4, 4).status == ImageStatus.Unavailable && missing.writeClipboard() == ImageStatus.Unavailable
}
`, sdk, undefined, { native: true }))
assert.throws(() => launch(module), /Unsupported import: hop\.nativeImage/)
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
      calls.push([op, op <= 1 ? null : id, op === 4 || op === 9 ? null : x, y, w, h])
      if (op === 8) return w === 0 ? -5 : 14
      if (op === 9) {
        if (h === 75) return -1
        const data = [null, [42, 43, 44, 255], [137, 80, 78, 71], [255, 216]][w]
        if (y < data.length) return -7
        new Uint8Array(mem, x, y).set(data)
        return data.length
      }
      return [11, -1, 13, 12, 0, 0, -1, 0][op]
    },
  },
})
assert.ok(instance.exports.test())
assert.deepEqual(calls, [
  [0, null, 8, 2000, 2, 1], [4, 11, null, 0, 0, 0], [3, 11, 1, 0, 1, 1],
  [2, 12, 0, 0, 32, 32], [8, 11, 0, 0, 1000, 0], [8, 11, 0, 0, 0, 0],
  [7, 11, 0, 0, 0, 0], [9, 14, null, 3, 1, 0], [9, 14, null, 6, 1, 0],
  [9, 14, null, 6, 2, 0], [9, 14, null, 6, 3, 90], [9, 14, null, 6, 3, 75],
  [7, 14, 0, 0, 0, 0], [7, 12, 0, 0, 0, 0],
  [5, 13, 23, 0, 0, 0], [6, 13, 0, 0, 0, 0], [7, 13, 0, 0, 0, 0], [1, null, 10, 64, 1000, 0],
])
console.log('Spark scoped image handles passed')
