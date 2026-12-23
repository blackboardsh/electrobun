import assert from 'node:assert/strict'
import { test } from 'node:test'
import { mkdtempSync,rmSync,readFileSync } from 'node:fs'
import { archive, verify, download } from './archive.mjs'
import {tmpdir} from 'node:os'
import {join} from 'node:path'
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

test('a bad mirror falls back once and a second mismatch is fatal',t=>{
  const dir=mkdtempSync(join(tmpdir(),'archive-'))
  t.after(()=>rmSync(dir,{recursive:true,force:true}))
  const pin=archive(version,'Linux','X64')
  const urls=[]
  const run=(_,args)=>urls.push(args.at(-3))
  let checks=0
  assert.throws(()=>download(join(dir,'zig'),pin,run,()=>{checks++;throw Error('bad digest')}),/bad digest/)
  assert.equal(checks,2)
  assert.equal(urls.length,2)
  assert.equal(urls[1],pin.url)
})
