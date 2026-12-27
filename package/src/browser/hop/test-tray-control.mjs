import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { compile } from './compiler.js'
import { launch } from './guest.js'

const sdk = readFileSync(new URL('../../sdks/hop/index.ts', import.meta.url), 'utf8')
const module = await WebAssembly.compile(await compile(`
import { Tray, TrayClick, TrayButton, TrayMenuTrigger, TrayStatus } from "electrobun"
let clicked = false
export function click(id: i32, flags: i32): void {
  const c = new TrayClick(flags)
  clicked = id == 23 && c.button == TrayButton.Right && c.control && c.alt && !c.shift && !c.meta
}
export function test(): bool {
  const tray = new Tray("test")
  if (!clicked || tray.setTooltip("tooltip") != TrayStatus.Unavailable
    || tray.onClick("click") || tray.updateMenu("[]") != TrayStatus.WouldBlock
    || tray.setMenuTrigger(TrayMenuTrigger.Manual) || tray.popupMenu() || tray.popupMenuAtCursor()
    || tray.popupMenuAt(-7.5, 3) || tray.getBoundsLogical() !== null) return false
  const r = tray.getPopupBounds(100, 50, 1.5)
  return r !== null && r.x == -201 && r.y == 13 && r.width == 100 && r.height == 50
}
`, sdk, undefined, { native: true }))
assert.throws(() => launch(module, { assets: new Map() }), /Unsupported import: hop\.trayControl/)
const calls = []
const instance = await WebAssembly.instantiate(module, {
  env: { abort() { throw Error('unexpected guest abort') } },
  hop: {
    createTray: () => 23,
    trayControl(id, op, ptr, arg) {
      assert.equal(id, 23)
      const mem = instance.exports.memory.buffer
      const value = Buffer.from(mem, ptr, new DataView(mem).getUint32(ptr - 4, true)).toString('utf16le')
      calls.push([op, value])
      if (op === 3) assert.equal(arg, 4)
      if (op === 6) assert.deepEqual([...new Float64Array(mem, arg, 2)], [-7.5, 3])
      if (op === 8) {
        const rect = new Float64Array(mem, arg, 4)
        assert.deepEqual([...rect], [100, 50, 1.5, 0])
        rect.set([-201, 13, 100, 50])
      }
      return ({ 0: -1, 2: -8, 7: -1 })[op] ?? 0
    },
  },
})
instance.exports.click(23, 2 | 8 | 16)
assert.ok(instance.exports.test())
assert.deepEqual(calls, [[0, 'tooltip'], [1, 'click'], [2, '[]'], [3, ''], [4, ''], [5, ''], [6, ''], [7, ''], [8, '']])
console.log('Spark mock tray controls passed')
