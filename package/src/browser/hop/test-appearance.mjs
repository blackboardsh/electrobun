import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from './compiler.js'
import { launch } from './guest.js'

const sdk = readFileSync(new URL('../../sdks/hop/index.ts', import.meta.url), 'utf8')
const module = await WebAssembly.compile(await compile(`
import { SystemAppearance, SystemColorScheme, AppearancePreference } from "electrobun"

export function unsupported(): void {
  assert(!SystemAppearance.onChange("changed"))
  assert(SystemAppearance.get() === null)
}
export function subscribe(): bool { return SystemAppearance.onChange("changed") }
export function detach(): bool { return SystemAppearance.onChange("") }
export function changed(): void {
  const s = assert(SystemAppearance.get())
  assert(s.colorScheme == SystemColorScheme.Dark)
  assert(s.hasAccent && s.accentRGBA == 0xff2244aa)
  assert(s.highContrast == AppearancePreference.Off)
  assert(s.reducedMotion == AppearancePreference.On)
}
export function partial(): bool {
  const s = SystemAppearance.get()
  return s !== null && s.colorScheme == SystemColorScheme.Light
    && !s.hasAccent && s.accentRGBA == 0
    && s.highContrast == AppearancePreference.On
    && s.reducedMotion == AppearancePreference.Unknown
}
export function transparent(): bool {
  const s = SystemAppearance.get()
  return s !== null && s.hasAccent && s.accentRGBA == 0
    && s.colorScheme == SystemColorScheme.Unknown
}
`, sdk))

// The preview has no system source. No subscription or timer is created.
assert.deepEqual(launch(module, { assets: new Map() })('unsupported'), [])

let sample
const subscriptions = []
const instance = await WebAssembly.instantiate(module, {
  env: { abort() { throw Error('unexpected guest abort') } },
  hop: {
    windowCommand(op, id, p, out, len) {
      assert.equal(id, 0)
      if (!sample) return 0
      const memory = instance.exports.memory.buffer
      if (op === 34) {
        const bytes = new DataView(memory).getUint32(p - 4, true)
        subscriptions.push(Buffer.from(memory, p, bytes).toString('utf16le'))
      } else {
        assert.equal(op, 33)
        assert.equal(len, 12)
        const view = new DataView(memory, out, len)
        sample.forEach((word, i) => view.setUint32(i * 4, word, true))
      }
      return 1
    },
  },
})
instance.exports.unsupported()
sample = [5, 4, 0]
assert.ok(instance.exports.subscribe())
assert.ok(instance.exports.partial())
sample = [2, 0, 0]
assert.ok(instance.exports.transparent())
sample = [15, 9, 0xff2244aa]
instance.exports.changed()
assert.ok(instance.exports.detach())
assert.deepEqual(subscriptions, ['changed', ''])
console.log('Spark system appearance guest and desktop fallback checks passed')
