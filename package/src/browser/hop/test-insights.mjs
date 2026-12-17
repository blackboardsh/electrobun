import { readFileSync } from 'node:fs'
import assert from 'node:assert/strict'
import { compile } from './compiler.js'
import { launch } from './guest.js'

const sdk = readFileSync(new URL('../../sdks/hop/index.ts', import.meta.url), 'utf8')
const module = await WebAssembly.compile(await compile(`
import { Insights } from "electrobun"
export function start(): void {
  if (Insights.available()) unreachable()
  Insights.setEnabled(true)
  if (Insights.track("tested") || Insights.getInstallationId() !== null) unreachable()
  Insights.setEnabled(false)
}
export function run(): bool {
  if (!Insights.available() || Insights.getInstallationId() != "abc") return false
  Insights.setEnabled(true)
  Insights.identify("account")
  const result = Insights.track("tested")
  Insights.reset()
  Insights.flush()
  Insights.setEnabled(false)
  return result
}
`, sdk))
assert.throws(() => launch(module), /insights/)
assert.deepEqual(launch(module, { assets: new Map() })('start'), [])

const calls = []
const instance = await WebAssembly.instantiate(module, {
  env: { abort() { throw Error('guest abort') } },
  hop: {
    insights(action, name, value, ptr, capacity) {
      calls.push(action)
      const view = new DataView(instance.exports.memory.buffer)
      function string(p) {
        return Buffer.from(view.buffer, p, view.getUint32(p - 4, true)).toString('utf16le')
      }
      if (action === 7) {
        assert.ok(capacity >= 3)
        new Uint8Array(view.buffer, ptr, 3).set(Buffer.from('abc'))
        return 3
      }
      if (action === 4) assert.equal(string(name), 'account')
      if (action === 3) {
        assert.equal(string(name), 'tested')
        assert.equal(string(value), '{}')
      }
      return 1
    },
  },
})
assert.equal(instance.exports.run(), 1)
assert.deepEqual(calls, [0, 7, 1, 4, 3, 5, 6, 2])
console.log('Spark Insights dispatch and preview isolation passed')
