import { fileURLToPath } from "node:url"
import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import { copyFileSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { test } from "node:test"

test("Spark sidecars use bounded UTF-8, byte views and explicit readiness", async (t) => {
  const cwd = mkdtempSync(join(tmpdir(), "spark-sidecar-"))
  t.after(() => rmSync(cwd, { recursive: true, force: true }))
  copyFileSync(new URL("./index.ts", import.meta.url), join(cwd, "index.ts"))
  writeFileSync(join(cwd, "suite.ts"), `
import { sidecarStart, sidecarRead, sidecarWrite, sidecarReady, sidecarCloseInput,
  sidecarWait, sidecarCancel, sidecarRelease, SidecarStream, SidecarStatus } from "./index"
export function testBindings(): void {
  assert(sidecarStart("", "notify") == SidecarStatus.InvalidArgument)
  assert(sidecarStart("🐇".repeat(17000), "notify") == SidecarStatus.InvalidArgument)
  const id = sidecarStart('{"name":"reader","args":["🐇"]}', "notify")
  assert(id == 11)
  const bytes = new Uint8Array(10)
  const part = bytes.subarray(2)
  assert(sidecarRead(id, SidecarStream.Stdout, part) == SidecarStatus.WouldBlock)
  assert(sidecarReady(id, SidecarStream.Stdout) == 0)
  assert(sidecarRead(id, SidecarStream.Stdout, part) == 3)
  assert(bytes[0] == 0 && bytes[2] == 8 && bytes[4] == 42)
  assert(sidecarWrite(id, part) == 2)
  assert(sidecarCloseInput(id) == 0)
  assert(sidecarWait(id, 5000) == 0)
  assert(sidecarCancel(id) == 0)
  assert(sidecarRelease(id) == 0)
}
`)
  const compiler = process.env.ASC ? [process.env.ASC] : [
    process.execPath, fileURLToPath(new URL("../../browser/hop/node_modules/assemblyscript/bin/asc.js", import.meta.url)),
  ]
  execFileSync(compiler[0], [...compiler.slice(1), "suite.ts", "-o", "suite.wasm", "--runtime", "stub"], { cwd })
  const calls = []
  const { instance } = await WebAssembly.instantiate(readFileSync(join(cwd, "suite.wasm")), {
    env: { abort() { assert.fail("guest assertion failed") } },
    hop: {
      sidecar(op, id, ptr, length, value) {
        const bytes = new Uint8Array(instance.exports.memory.buffer, ptr, length)
        calls.push(op)
        if (op === 1) {
          assert.deepEqual(JSON.parse(new TextDecoder().decode(bytes)), { name: "reader", args: ["🐇"] })
          return 11
        }
        assert.equal(id, 11)
        if (op === 7) {
          assert.equal(value, 1)
          assert.equal(length, 8)
          if (calls.length === 2) return -8
          bytes.set([8, 0, 42])
          return 3
        }
        if (op === 8) {
          assert.deepEqual([...bytes.slice(0, 3)], [8, 0, 42])
          return 2
        }
        if (op === 2) assert.equal(value, 5000)
        if (op === 4) assert.equal(value, 1)
        return 0
      },
    },
  })
  instance.exports.testBindings()
  assert.deepEqual(calls, [1, 7, 4, 7, 8, 5, 2, 6, 3])
})
