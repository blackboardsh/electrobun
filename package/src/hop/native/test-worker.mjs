// Run against a staged native devkit. Compile through the normal CLI for
// the positive case. Bypass build-time checks for the runner rejection tests.
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { compile } from '../../browser/hop/compiler.js'

const [, , worker, compiler] = process.argv
if (!worker || !compiler) throw Error('Usage: node test-worker.mjs <spark-worker> <hop-compiler.mjs>')
const work = mkdtempSync(join(tmpdir(), 'spark worker 雪 '))
const wasm = join(work, 'echo.wasm')
function exec(command, args, input) {
  const child = spawnSync(command, args, { input, timeout: 30000, maxBuffer: 2 << 20 })
  if (child.error) throw child.error
  assert.equal(child.signal, null)
  return child
}
try {
  const built = exec(process.execPath, [compiler, join(import.meta.dirname, 'fixture/sidecar/echo.ts'), wasm, '--worker'])
  assert.equal(built.status, 0, built.stderr.toString())
  const bytes = Buffer.alloc(3 * 65536 + 7)
  for (let i = 0; i < bytes.length; i++) bytes[i] = i % 256
  const arg = '🐇 --one argument $HOME'
  const echo = exec(worker, [wasm, arg], bytes)
  assert.equal(echo.status, 0, echo.stderr.toString())
  assert.deepEqual(echo.stdout, bytes)
  assert.equal(echo.stderr.toString(), arg)
  const empty = exec(worker, [wasm], Buffer.alloc(0))
  assert.equal(empty.status, 0, empty.stderr.toString())
  assert.equal(empty.stderr.length + empty.stdout.length, 0)

  async function check(source, expected) {
    writeFileSync(wasm, await compile(source, {}, undefined, { native: true }))
    const result = exec(worker, [wasm], Buffer.alloc(0))
    assert.equal(result.status, expected, result.stderr.toString())
    assert.equal(result.stdout.length, 0)
  }
  await check(`@external("hop", "writeStdout") declare function write(p: i32, n: i32): i32
    export function run(): i32 {
      return write(-1, 4) == -1 && write(0, 65537) == -1 &&
        write(2147483647, 2) == -1 && write(1, -1) == -1 ? 19 : 2
    }`, 19)
  for (const [ns, name] of [['hop', 'window'], ['hop', 'sidecar'], ['wasi_snapshot_preview1', 'fd_write']]) {
    await check(`@external("${ns}", "${name}") declare function restricted(): void
      export function run(): i32 { restricted(); return 0 }`, 1)
  }
  await check('export function start(): void {}', 1)
  await check('export function run(): i32 { return 256 }', 1)
  await check('export function run(n: i32): i32 { return n }', 1)
  await check('export function run(): i32 { unreachable(); return 0 }', 1)
  console.log('Headless Spark worker, stdio, bounded memory access and import policy passed')
} finally {
  rmSync(work, { recursive: true, force: true })
}
