// Compile the real SDK but give the guest an entirely synthetic clipboard.
import { readFileSync } from 'node:fs'
import assert from 'node:assert/strict'
import { compile } from './compiler.js'
import { launch } from './guest.js'
import { desktopImports } from './desktop.js'

const sdk = readFileSync(new URL('../../sdks/hop/index.ts', import.meta.url), 'utf8')
const module = await WebAssembly.compile(await compile(`
import { clipboardReadHTML, clipboardWriteHTML } from "electrobun"

export function copy(): bool {
  const png = new Uint8Array(10)
  png.set([0, 137, 80, 78, 71, 13, 10, 26, 10, 0])
  return clipboardWriteHTML("<b>東京</b>", "東京", png.subarray(1, 9))
}
export function plain(): bool { return clipboardWriteHTML("<hr>", "") }
export function invalid(): bool {
  return !clipboardWriteHTML("bad\\0html", "title")
    && !clipboardWriteHTML("ok", "bad\\0fallback")
    && !clipboardWriteHTML("ok", "title", new Uint8Array(0))
    && !clipboardWriteHTML("東京".repeat(180000), "title")
}
export function missing(): bool { return clipboardReadHTML() === null }
export function empty(): bool { return clipboardReadHTML() == "" }
export function paste(): bool { return clipboardReadHTML() == "<p>π</p>" }
`, sdk, undefined, { native: true }))

for (const desktop of [undefined, { assets: new Map() }]) {
  assert.throws(() => launch(module, desktop), /Unsupported import: hop\.clipboard/)
}
const writes = []
const reads = []
let supported = true
function bytes(p, n) { return Buffer.from(instance.exports.memory.buffer, p, n) }
const instance = await WebAssembly.instantiate(module, {
  env: { abort() { throw Error('unexpected guest abort') } },
  hop: {
    clipboardWriteHTML(html, n, text, m, png, len) {
      assert.ok(html > 0 && text > 0)
      writes.push([bytes(html, n).toString(), bytes(text, m).toString(), png ? [...bytes(png, len)] : null])
      return Number(supported)
    },
    clipboardReadHTML(p, capacity) {
      const next = reads.shift()
      if (typeof next === 'number') return next
      const data = Buffer.from(next)
      assert.ok(data.length <= capacity)
      bytes(p, capacity).set(data)
      return data.length
    },
  },
})
const guest = instance.exports
assert.ok(guest.invalid())
assert.ok(guest.copy())
assert.ok(guest.plain())
supported = false
assert.equal(guest.plain(), 0)
assert.deepEqual(writes, [
  ['<b>東京</b>', '東京', [137, 80, 78, 71, 13, 10, 26, 10]],
  ['<hr>', '', null],
  ['<hr>', '', null],
])
reads.push(-1, '', 65536, '<p>π</p>', 8192, 8193, (1 << 20) + 1)
assert.ok(guest.missing())
assert.ok(guest.empty())
assert.ok(guest.paste())
assert.ok(guest.missing())
assert.ok(guest.missing())
assert.equal(reads.length, 0)

// A guest using the original helpers must still link without any new imports.
const legacy = await WebAssembly.compile(await compile(`
import { clipboardReadImage, clipboardWriteImage, clipboardReadText, clipboardReadTextBounded, clipboardWriteText } from "electrobun"
export function defaultText(): string {
  const callback: () => string = clipboardReadText
  return callback()
}
export function boundedText(limit: i32): string { return clipboardReadTextBounded(limit) }
export function check(): bool {
  clipboardWriteText("copy")
  const image = clipboardReadImage()
  return clipboardReadText() == "text" && image !== null && clipboardWriteImage(image)
}
`, sdk, undefined, { native: true }))
const capacities = []
let clipboard = 'text'
const legacyInstance = await WebAssembly.instantiate(legacy, {
  env: { abort() { throw Error('unexpected legacy guest abort') } },
  hop: {
    clipboardWriteText() {},
    clipboardReadText(p, capacity) {
      capacities.push(capacity)
      if (typeof clipboard === 'number') return clipboard
      const data = Buffer.from(clipboard)
      if (data.length > capacity) return 0
      data.copy(Buffer.from(legacyInstance.exports.memory.buffer, p, data.length))
      return data.length
    },
    clipboardImage(write, p, n) {
      const signature = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10])
      if (!n) return signature.length
      const out = Buffer.from(legacyInstance.exports.memory.buffer, p, n)
      if (write) return Number(signature.equals(out))
      signature.copy(out)
      return signature.length
    },
  },
})
assert.ok(legacyInstance.exports.check())
function text(instance, ptr) {
  const memory = instance.exports.memory.buffer
  const length = new DataView(memory).getUint32(ptr - 4, true)
  return Buffer.from(memory, ptr, length).toString('utf16le')
}
const large = 'x'.repeat(65534) + '雪' // 65,537 UTF-8 bytes
clipboard = large
assert.equal(text(legacyInstance, legacyInstance.exports.defaultText()), '')
assert.equal(text(legacyInstance, legacyInstance.exports.boundedText(65537)), large)
clipboard = 'changed'
assert.equal(text(legacyInstance, legacyInstance.exports.boundedText(7)), clipboard)
clipboard = 'x'.repeat((1 << 20) + 1)
assert.equal(text(legacyInstance, legacyInstance.exports.boundedText(1 << 20)), '')
for (const limit of [-1, 0, (1 << 20) + 1])
  assert.equal(text(legacyInstance, legacyInstance.exports.boundedText(limit)), '')
assert.deepEqual(capacities, [65536, 65536, 65537, 7, 1 << 20])
for (const invalid of [-1, 9]) {
  clipboard = invalid
  assert.equal(text(legacyInstance, legacyInstance.exports.boundedText(8)), '')
}

// Spark OS uses only its virtual clipboard, with the same original import.
const virtual = desktopImports(() => tab.exports.memory.buffer, assert.fail, assert.fail, {})
const tab = await WebAssembly.instantiate(legacy, {
  env: { abort: assert.fail }, hop: virtual.methods,
})
virtual.sync({ clipboard: large })
assert.equal(text(tab, tab.exports.defaultText()), '')
assert.equal(text(tab, tab.exports.boundedText(65537)), large)
console.log('Native Spark HTML, virtual and legacy clipboard guest checks passed')
