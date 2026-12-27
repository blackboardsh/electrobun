import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from './compiler.js'
import { launch } from './guest.js'

const sdk = readFileSync(new URL('../../sdks/hop/index.ts', import.meta.url), 'utf8')
const module = await WebAssembly.compile(await compile(`
import { BrowserView, WebviewOutputCapability, WebviewOutputStatus, WebviewPageSettings } from "electrobun"

export function request(): bool {
  const view = new BrowserView(0, "views://mainview/index.html")
  const page = new WebviewPageSettings(612.5, 792, 1, 2, 3, 4)
  return (view.outputCapabilities() & WebviewOutputCapability.PDFSettings) != 0
    && view.savePDF("done", page) == WebviewOutputStatus.Ok
    && view.cancelOutput() == WebviewOutputStatus.Ok
    && view.saveSnapshot("done") == WebviewOutputStatus.WouldBlock
    && view.print("done") == WebviewOutputStatus.Unavailable
}
export function done(id: i32, status: i32): void {}
`, sdk, undefined, { native: true }))
assert.throws(() => launch(module, { assets: new Map() }), /Unsupported import: hop\.browserViewOutput/)
const calls = []
const instance = await WebAssembly.instantiate(module, {
  env: { abort() { throw Error('unexpected guest abort') } },
  hop: {
    browserView: () => 7,
    browserViewOutput(op, id, handler, ptr) {
      const mem = instance.exports.memory.buffer
      const length = new DataView(mem).getUint32(handler - 4, true)
      const name = Buffer.from(mem, handler, length).toString('utf16le')
      calls.push([op, id, name, ptr ? Array.from(new Float64Array(mem, ptr, 6)) : null])
      return ({ 0: 18, 2: 0, '-1': 0, 4: -8, 1: -1 })[op]
    },
  },
})
assert.ok(instance.exports.request())
assert.deepEqual(calls, [
  [0, 7, '', null],
  [2, 7, 'done', [612.5, 792, 1, 2, 3, 4]],
  [-1, 7, '', null],
  [4, 7, 'done', null],
  [1, 7, 'done', null],
])
console.log('Spark view output guest checks passed')
