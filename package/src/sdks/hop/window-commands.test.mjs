import { fileURLToPath } from "node:url"
import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import { copyFileSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { after, test } from "node:test"

const work = mkdtempSync(join(tmpdir(), "spark-windows-"))
after(() => rmSync(work, { recursive: true, force: true }))
copyFileSync(new URL("./index.ts", import.meta.url), join(work, "index.ts"))
writeFileSync(join(work, "fixture.ts"), `
import { pointerPassthrough, BrowserWindow, Display, Rect, focusWindow, bestDisplay, logicalToPhysical, physicalToLogical, onDisplayChange } from "./index"
export function overlay(): void {
  pointerPassthrough(true)
  pointerPassthrough(false)
}
export function check(): void {
  const owner = BrowserWindow.primary()
  const child = new BrowserWindow("Inspector")
  if (!focusWindow(child.id) || focusWindow(99)) unreachable()
  if (!child.setContentLimits(140, 210, 780, 0, "done") || !child.setResizable(false)) unreachable()
  if (!child.setParent(owner, true) || !child.setParent(null)) unreachable()
  if (!onDisplayChange("updated") || !onDisplayChange("")) unreachable()
  const r = new Rect(-40, 5, 5, 10)
  const monitor = new Display(77, new Rect(-80, 0, 80, 80), r, 2, false)
  const primary = new Display(78, new Rect(0, 0, 80, 80), r, 1, true)
  if (bestDisplay([primary, monitor], r) !== monitor) unreachable()
  const pixels = logicalToPhysical(monitor, r)
  if (!pixels || pixels.x != 80 || pixels.y != 10) unreachable()
  const roundTrip = physicalToLogical(monitor, pixels!)
  if (!roundTrip || roundTrip.x != r.x || roundTrip.y != r.y) unreachable()
}
export function unsupported(): void {
  const main = BrowserWindow.primary()
  if (main.setParent(null) || main.setResizable(false) || onDisplayChange("wake")) unreachable()
  const r = new Rect(1,2,3,4)
  const d = new Display(1,r,r,1,true)
  if (bestDisplay([d],r) || logicalToPhysical(d,r) || physicalToLogical(d,r)) unreachable()
}
`)
const compiler = process.env.ASC ? [process.env.ASC] : [
  process.execPath, fileURLToPath(new URL("../../browser/hop/node_modules/assemblyscript/bin/asc.js", import.meta.url)),
]
execFileSync(compiler[0], [...compiler.slice(1), "fixture.ts", "-o", "fixture.wasm", "--runtime", "stub"], { cwd: work })
const module = new WebAssembly.Module(readFileSync(join(work, "fixture.wasm")))
function instantiate(windowCommand, pointerPassthrough = () => assert.fail("unexpected passthrough")) {
  return new WebAssembly.Instance(module, { hop: { windowCommand, pointerPassthrough }, env: { abort() { assert.fail("guest aborted") } } }).exports
}

test("guest preserves primary versus detach and packs display snapshots in logical units", () => {
  const calls = []
  const guest = instantiate((op, id, p, x, y) => {
    const memory = guest.memory.buffer
    const name = Buffer.from(memory, p, new DataView(memory).getUint32(p-4, true)).toString("utf16le")
    if (op === 0) return 7
    if (op === 32 && id !== 7) return 0
    if (op === 25) calls.push([op, id, name, ...new Int32Array(memory, x, 4)])
    else if (op < 29 || op === 32) calls.push([op, id, name, x, y])
    else {
      const data = new Float64Array(memory, x, 4 + 6 * y)
      if (op === 29) {
        assert.deepEqual([...data], [-40,5,5,10, 0,0,80,80,1,1, -80,0,80,80,2,0])
        return 2
      }
      assert.deepEqual([...data.slice(4)], [-80,0,80,80,2,0])
      if (op === 31) assert.deepEqual([...data.slice(0,4)], [80,10,10,20])
      data.set(op === 30 ? [80,10,10,20] : [-40,5,5,10])
    }
    return 1
  })
  guest.check()
  assert.deepEqual(calls, [
    [32,7,"",0,0], [25,7,"done",140,210,780,0], [26,7,"",0,0],
    [27,7,"",0,1], [27,7,"",-1,0],
    [28,0,"updated",0,0], [28,0,"",0,0],
  ])
})

test("legacy hosts return false and null for unsupported operations", () => {
  instantiate(() => 0).unsupported()
})

test("pointer passthrough is an explicit boolean launch option", () => {
  const values = []
  const guest = instantiate(() => 0, value => values.push(value))
  assert.deepEqual(values, [])
  guest.overlay()
  assert.deepEqual(values, [1, 0])
})
