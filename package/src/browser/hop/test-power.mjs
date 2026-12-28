import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from './compiler.js'
import { launch } from './guest.js'

const sdk = readFileSync(new URL('../../sdks/hop/index.ts', import.meta.url), 'utf8')
const module = await WebAssembly.compile(await compile(`
import { PowerState, PowerEvent, PowerFlag, SleepInhibitor, SleepInhibitorKind } from "electrobun"
export function test(): bool {
  if (!PowerState.onChange("changed")) return false
  const p = PowerState.get()
  if (!p || p.event != PowerEvent.Snapshot || p.externalPower != PowerFlag.No
    || p.batteryPresent != PowerFlag.Yes || p.batteryPercent != -1 || p.charging != PowerFlag.Unknown
    || p.locked != PowerFlag.Unknown || !p.sleepNotifications) return false
  const guard = SleepInhibitor.acquire(SleepInhibitorKind.System, "mock")
  return guard !== null && guard.release() && !guard.release()
    && SleepInhibitor.acquire(SleepInhibitorKind.Display, "mock") === null
    && PowerState.onChange("") && PowerState.get() === null
}
export function changed(): void {}
`, sdk, undefined, { native: true }))
assert.throws(() => launch(module, { assets: new Map() }), /Unsupported import: hop\.powerCommand/)
const calls = []
const instance = await WebAssembly.instantiate(module, {
  env: { abort() { throw Error('unexpected guest abort') } },
  hop: {
    powerCommand(op, arg, ptr) {
      const mem = instance.exports.memory.buffer
      const name = Buffer.from(mem, ptr, new DataView(mem).getUint32(ptr - 4, true)).toString('utf16le')
      calls.push([op, op ? arg : null, name])
      if (!op) {
        if (calls.length > 2) return -1
        new Uint8Array(mem, arg, 7).set([0, 1, 255, 255, 255, 1, 3])
      }
      return op === 2 ? (arg === 1 ? 45 : -1) : 0
    },
  },
})
assert.ok(instance.exports.test())
assert.deepEqual(calls, [
  [1, 0, 'changed'], [0, null, ''], [2, 1, 'mock'], [3, 45, ''],
  [2, 2, 'mock'], [1, 0, ''], [0, null, ''],
])
console.log('Spark mock power state and inhibitor checks passed')
