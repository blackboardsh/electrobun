import assert from 'node:assert/strict'
import { readFileSync, writeFileSync } from 'node:fs'
import { compile } from '../../browser/hop/compiler.js'
import { launch } from '../../browser/hop/guest.js'

const sdk = readFileSync(new URL('../../sdks/hop/index.ts', import.meta.url), 'utf8')
// Keep the original six-command workload in sync with host.zig. The desktop
// starter may use imports that neither benchmark engine implements.
const counter = bump => `
import { window, tray, trayItem, trayCheckbox, signal } from "electrobun"
let count: i32 = 0
let dark = false

export function start(): void {
  window("Hello Spark")
  tray("Show Hello Spark")
  updateTheme()
  trayItem("Reset Counter", "reset")
  signal("count", count)
}
function updateTheme(): void {
  trayCheckbox("Dark Mode", "toggleDark", dark)
  signal("dark", dark ? 1 : 0)
}
export function toggleDark(): void {
  dark = !dark
  updateTheme()
}
export function bump(): void {
  ${bump}
  signal("count", count)
}
export function reset(): void {
  count = 0
  signal("count", count)
}
`
const hello = counter('count += 1')
const work = `
export function work(): i32 {
  let n: i32 = 7
  for (let i = 0; i < 1000000; i++) n = n * 1664525 + 1013904223
  return n
}
`

for (const [name, src] of Object.entries({
  hello,
  compute: hello + work,
  loop: counter('while (true) {}'),
  pure: work,
})) {
  const bytes = await compile(src, sdk)
  const module = await WebAssembly.compile(bytes)
  if (name === 'pure') {
    assert.deepEqual(WebAssembly.Module.imports(module), [])
    assert.equal(new WebAssembly.Instance(module).exports.work(), -408214969)
  } else {
    const guest = launch(module)
    assert.deepEqual(guest('start'), [
      { kind: 'window', name: 'Hello Spark', value: undefined },
      { kind: 'tray', name: 'Show Hello Spark', value: undefined },
      { kind: 'menu', name: 'Dark Mode', value: { handler: 'toggleDark', checked: false } },
      { kind: 'signal', name: 'dark', value: 0 },
      { kind: 'menu', name: 'Reset Counter', value: { handler: 'reset' } },
      { kind: 'signal', name: 'count', value: 0 },
    ])
    // Only the native metered runners should execute the infinite bump.
    if (name !== 'loop') {
      assert.deepEqual(guest('bump'), [{ kind: 'signal', name: 'count', value: 1 }])
      assert.deepEqual(guest('toggleDark'), [
        { kind: 'menu', name: 'Dark Mode', value: { handler: 'toggleDark', checked: true } },
        { kind: 'signal', name: 'dark', value: 1 },
      ])
      assert.deepEqual(guest('reset'), [{ kind: 'signal', name: 'count', value: 0 }])
    }
  }
  writeFileSync(name + '.wasm', bytes)
  console.log(name + '.wasm', bytes.length, 'bytes')
}
