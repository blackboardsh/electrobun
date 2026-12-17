import { readFileSync } from 'node:fs'
import assert from 'node:assert/strict'
import { compile } from './compiler.js'
import { launch } from './guest.js'

const sdk = readFileSync(new URL('../../sdks/hop/index.ts', import.meta.url), 'utf8')
const module = await WebAssembly.compile(await compile(`
import { updaterNextEvent, updaterOperation, updaterAvailable, updaterState, updaterCheck, updaterDownload, updaterRequestApply, updaterApproveApply, updaterCancel, updaterReconcile } from "electrobun"

export function unsupported(): bool {
  return !updaterAvailable() && updaterState() === null && updaterCheck().error == "UpdaterUnavailable"
}

export function checkPreview(): void { assert(unsupported()) }

export function run(): bool {
  if (!updaterAvailable()) return false
  const s = updaterState()
  if (!s || s.version != "1.0" || s.channel != "beta" || s.operation != "requestApply"
    || s.operationState != "awaitingApproval" || s.preparedHash != "hash" || s.updateVersion != "2.0"
    || !s.updateAvailable || !s.updateReady || s.quitReady || s.error != "") return false
  const op = updaterOperation("id")
  const event = updaterNextEvent(123)
  if (!op || op.operation != "check" || op.state != "completed" || !op.updateAvailable || op.updateReady || op.updateVersion != "2.0") return false
  if (!event || event.nextSequence != 125 || !event.overflow || event.operationId != "id" || event.status != "progress" || event.progress != 0.25) return false
  return updaterCheck().operationId == "id" && updaterDownload().accepted
    && updaterRequestApply().accepted && updaterApproveApply(s.operationId, s.approvalId, true).accepted
    && updaterApproveApply(s.operationId, s.approvalId, false).error == "veto π"
    && updaterCancel(s.operationId).accepted && updaterReconcile().accepted
}
`, sdk))
assert.throws(() => launch(module), /updater/)
assert.deepEqual(launch(module, {})("checkPreview", [], {}, {}), [])
const calls = []
let supported = false
const instance = await WebAssembly.instantiate(module, {
  env: { abort() { throw Error('guest abort') } },
  hop: {
    updater(action, operation, approval, ptr, capacity) {
      if (!supported) return 0
      calls.push(action)
      if (action === 0) return 1
      const view = new DataView(instance.exports.memory.buffer)
      function string(p) {
        return Buffer.from(view.buffer, p, view.getUint32(p - 4, true)).toString('utf16le')
      }
      assert.equal(string(operation), action === 10 ? '123' : [5, 6, 7, 9].includes(action) ? 'id' : '')
      assert.equal(string(approval), [5, 6].includes(action) ? 'approval' : '')
      const fields = action === 9 ? ['check', 'completed', '', '2.0', '1', '']
        : action === 10 ? ['125', '1', 'id', 'progress', 'downloading', '0.25', '']
        : action === 1
        ? ['1.0', 'beta', 'id', 'requestApply', 'awaitingApproval', '2.0', 'approval', 'hash', '1', '1', '', '']
        : action === 6 ? ['', 'id', 'veto π'] : ['1', 'id', '']
      let n = 0
      for (const field of fields) {
        const bytes = Buffer.from(field)
        assert.ok(n + 4 + bytes.length <= capacity)
        view.setUint32(ptr + n, bytes.length, true)
        new Uint8Array(view.buffer, ptr + n + 4, bytes.length).set(bytes)
        n += 4 + bytes.length
      }
      return n
    },
  },
})
assert.equal(instance.exports.unsupported(), 1)
supported = true
assert.equal(instance.exports.run(), 1)
assert.deepEqual(calls, [0, 1, 9, 10, 2, 3, 4, 5, 6, 7, 8])
console.log('Spark updater commands, approval IDs, unsupported state and Remix isolation passed')
