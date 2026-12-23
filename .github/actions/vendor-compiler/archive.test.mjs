import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readFileSync } from 'node:fs'
import { archive, verify } from './archive.mjs'
const version = readFileSync(new URL('../../../package/src/shared/build-dependencies.ts',import.meta.url),'utf8').match(/ZIG_VERSION\s*=\s*"([^"]+)"/)[1]
test('each release host gets an exact upstream archive',()=>{
  const keys = new Set()
  for (const os of ['macOS','Linux','Windows']) for (const arch of ['ARM64','X64']) {
    const pin=archive(version,os,arch)
    assert.match(pin.digest,/^[\da-f]{64}$/)
    assert.ok(pin.url.startsWith('https://ziglang.org/download/'+version+'/zig-'))
    assert.ok(pin.name.endsWith(os==='Windows'?'.zip':'.tar.xz'))
    keys.add(pin.key)
  }
  assert.equal(keys.size,6)
  assert.equal(archive('unknown','Linux','X64'),undefined)
})
test('reject corrupted bytes before extraction',()=>{
  assert.throws(()=>verify(import.meta.filename,archive(version,'Linux','X64')),/Invalid cached Zig/)
})
