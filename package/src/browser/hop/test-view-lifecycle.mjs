import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from './compiler.js'
import { desktopImports } from './desktop.js'

const sdk = readFileSync(new URL('../../sdks/hop/index.ts', import.meta.url), 'utf8')
const wasm = await compile(`
import { BrowserView } from "electrobun"
export function subscribe(): bool {
  const view = new BrowserView(0, "https://example.org/", "legacy")
  return view.id == 7 && view.onLifecycle("lifecycle")
}
export function lifecycle(id: i32): bool {
  const e = BrowserView.lifecycle(id)
  return e !== null && e.phase == "failed" && e.reason == "network" && e.code == -12
    && e.url.length == 20000 && e.sequence == 9007199254740993
    && e.navigationId == 123 && e.documentEpoch == 12
}
export function absent(id: i32): bool { return BrowserView.lifecycle(id) === null }
`, sdk)

const calls = []
let active = false
const fields = ['failed', 'a'.repeat(20000), '9007199254740993', '123', '12', '-12', 'network']
const { instance } = await WebAssembly.instantiate(wasm, {
  env: { abort() { throw Error('unexpected guest abort') } },
  hop: {
    browserView(op, id, p) {
      const mem = instance.exports.memory.buffer
      const length = new DataView(mem).getUint32(p - 4, true)
      calls.push([op, id, Buffer.from(mem, p, length).toString('utf16le')])
      return op === 0 ? 7 : 1
    },
    browserViewEvent(id, field, ptr, cap) {
      if (!active || id !== 7) return 0
      const bytes = new TextEncoder().encode(fields[field])
      assert.ok(cap >= bytes.length)
      new Uint8Array(instance.exports.memory.buffer, ptr, cap).set(bytes)
      return bytes.length
    },
  },
})
assert.ok(instance.exports.subscribe())
assert.deepEqual(calls, [[0, 0, 'https://example.org/'], [21, 7, 'legacy'], [31, 7, 'lifecycle']])
assert.ok(instance.exports.absent(7))
active = true
assert.ok(instance.exports.absent(8))
assert.ok(instance.exports.lifecycle(7))
const { browserView } = desktopImports(() => {}, v => v, () => {}, {}).methods
const handle = browserView(0, 0, 'views://mainview/index.html', 0)
assert.ok(handle > 0)
assert.equal(browserView(31, handle, 'lifecycle', 0), 0)
console.log('Spark BrowserView lifecycle guest checks passed')
