import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { boundMemory, compile } from './compile.mjs'

const fixture = fileURLToPath(new URL('../fixture/component-vm/fixture.wasm', import.meta.url))
const allocation = (min, max) => 'wasm_rt_allocate_memory(&instance->w2c_memory, ' + min + ', ' + max + ', 0, 65536);'
test('match the main and component page ceilings while preserving smaller guest limits', () => {
  assert.equal(boundMemory(allocation(5, 65536)), allocation(5, 256))
  assert.equal(boundMemory(allocation(5, 65536), true), allocation(5, 4096))
  assert.equal(boundMemory(allocation(2, 16), true), allocation(2, 16))
  const small = allocation(1, 2)
  assert.throws(() => boundMemory(allocation(257, 300)), /256 pages/)
  assert.throws(() => boundMemory(allocation(4097, 5000), true), /4096 pages/)
  assert.throws(() => boundMemory(''), /single exported/)
  assert.throws(() => boundMemory(small + small), /single exported/)
  assert.throws(() => boundMemory(small + 'wasm_rt_allocate_funcref_table(&instance->w2c_T0, 0, 10000001);'), /function table/)
})
test('reject an invalid target or archive and respect offline mode before downloading', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'spark-compiler-test-'))
  const prior = { ...process.env }
  try {
    const options = { wasm: fixture, out: join(dir, 'out'), target: 'macos-arm64' }
    await assert.rejects(compile({ ...options, target: 'arm64-windows' }), /Usage/)
    await assert.rejects(compile({ ...options, out: fixture }), /overwrite/)
    await assert.rejects(compile({ ...options, wabt: fixture }), /SHA-256/)
    process.env.SPARK_AOT_CACHE = dir
    process.env.DASH_RELEASE_OFFLINE = 'yes'
    delete process.env.SPARK_WABT_ARCHIVE
    await assert.rejects(compile(options), /Offline Spark AOT/)
  } finally {
    for (const key of ['SPARK_AOT_CACHE', 'DASH_RELEASE_OFFLINE', 'SPARK_WABT_ARCHIVE']) {
      if (prior[key] === undefined) delete process.env[key]
      else process.env[key] = prior[key]
    }
    rmSync(dir, { recursive:true, force:true })
  }
})
test('cross-compile one library per desktop, strip symbols and omit original Wasm', {
  skip: process.env.SPARK_AOT_CROSS !== '1',
}, async () => {
  const dir = mkdtempSync(join(tmpdir(), 'spark cross build '))
  const wasm = join(dir, 'guest.wasm')
  const guest = readFileSync(fixture)
  const marker = 'spark-guest-sha256:' + createHash('sha256').update(guest).digest('hex')
  try {
    writeFileSync(wasm, guest)
    for (const os of ['linux', 'macos', 'windows']) for (const arch of ['arm64', 'x64']) {
      const target = os + '-' + arch
      const out = join(dir, target + '.bin')
      await compile({ target, wasm, out, component:true })
      const lib = readFileSync(out)
      assert.ok(lib.includes(marker), target)
      assert.ok(lib.includes('spark_aot_v1_call'), target)
      assert.ok(!lib.includes(guest), target)
      assert.ok(!lib.includes('w2c_spark_'), target)
      if (os === 'linux') {
        assert.equal(lib.readUInt32BE(), 0x7f454c46)
        assert.equal(lib.readUInt16LE(18), arch === 'arm64' ? 183 : 62)
        assert.ok(!lib.includes('.symtab'))
      } else if (os === 'macos') {
        assert.equal(lib.readUInt32LE(), 0xfeedfacf)
        assert.equal(lib.readUInt32LE(4), arch === 'arm64' ? 0x100000c : 0x1000007)
      } else {
        const pe = lib.readUInt32LE(0x3c)
        assert.equal(lib.readUInt32LE(pe), 0x4550)
        assert.equal(lib.readUInt16LE(pe + 4), arch === 'arm64' ? 0xaa64 : 0x8664)
        assert.equal(lib.readUInt32LE(pe + 16), 0)
      }
    }
  } finally {
    rmSync(dir, { recursive:true, force:true })
  }
})
