import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from './compiler.js'
import { launch } from './guest.js'

const sdk = readFileSync(new URL('../../sdks/hop/index.ts', import.meta.url), 'utf8')
const module = await WebAssembly.compile(await compile(`
import { BrowserView, BrowserViewLifecycleState } from "electrobun"
let view!: BrowserView
export function preview(): void {
  const page = new BrowserView(0, "views://mainview/index.html")
  assert(page.id > 0 && !page.onLifecycle("lifecycle"))
  assert(page.getLifecycleState() === null && page.exists())
}
export function subscribe(): bool {
  view = new BrowserView(0, "https://example.org/", "legacy")
  return view.id == 7 && view.onLifecycle("lifecycle")
}
export function absentState(): bool { return view.getLifecycleState() === null }
export function state(): bool {
  const s: BrowserViewLifecycleState | null = view.getLifecycleState()
  return s !== null && s.webviewId == 7 && s.sequence == 9007199254740995
    && s.navigationId == 9007199254740993 && s.documentEpoch == 9007199254740991
    && s.loading && !s.rendererGone && s.committedURL == "https://example.org/café"
}
export function gone(): bool {
  const s = view.getLifecycleState()
  return s !== null && !s.loading && s.rendererGone && s.navigationId == 0 && s.committedURL == ""
}
export function lifecycle(id: i32): bool {
  const e = BrowserView.lifecycle(id)
  return e !== null && e.phase == "failed" && e.reason == "network" && e.code == -12
    && e.url.length == 20000 && e.sequence == 9007199254740993
    && e.navigationId == 123 && e.documentEpoch == 12
}
export function absent(id: i32): bool { return BrowserView.lifecycle(id) === null }
`, sdk))

const commands = launch(module, { assets: new Map() })('preview')
assert.deepEqual(commands.map(c => [c.kind, c.value.op]), [['browserView', 0]])

const calls = []
let active = false
let snapshot = null
let stateReads = 0
const fields = ['failed', 'a'.repeat(20000), '9007199254740993', '123', '12', '-12', 'network']
const instance = await WebAssembly.instantiate(module, {
  env: { abort() { throw Error('unexpected guest abort') } },
  hop: {
    browserView(op, id, p) {
      const mem = instance.exports.memory.buffer
      const length = new DataView(mem).getUint32(p - 4, true)
      calls.push([op, id, Buffer.from(mem, p, length).toString('utf16le')])
      return op === 0 ? 7 : 1
    },
    browserViewEvent(id, field, ptr, cap) {
      if (field === 7) {
        assert.equal(id, 7)
        stateReads++
        if (!snapshot) return 0
        assert.ok(cap >= snapshot.length)
        new Uint8Array(instance.exports.memory.buffer, ptr, cap).set(snapshot)
        return snapshot.length
      }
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
assert.ok(instance.exports.absentState()) // Older host or no observation yet.
snapshot = Buffer.alloc(25)
assert.ok(instance.exports.absentState()) // Incomplete header.
snapshot = Buffer.concat([Buffer.alloc(26), Buffer.from('https://example.org/café')])
snapshot.writeBigUInt64LE(9007199254740995n, 0)
snapshot.writeBigUInt64LE(9007199254740993n, 8)
snapshot.writeBigUInt64LE(9007199254740991n, 16)
snapshot[24] = 1
assert.ok(instance.exports.state())
assert.equal(stateReads, 3)
active = true
assert.ok(instance.exports.absent(8))
assert.ok(instance.exports.lifecycle(7))
assert.ok(instance.exports.state())
assert.ok(instance.exports.lifecycle(7))
snapshot = snapshot.subarray(0, 26)
snapshot.writeBigUInt64LE(0n, 8)
snapshot[24] = 0
snapshot[25] = 1
assert.ok(instance.exports.gone())
snapshot = null
assert.ok(instance.exports.absentState())
console.log('Spark BrowserView lifecycle guest checks passed')
