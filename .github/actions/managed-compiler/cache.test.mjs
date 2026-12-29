import test from 'node:test'
import assert from 'node:assert/strict'
import { identity, checkInstall, verifyCompiler } from './cache.mjs'
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { ZIG_VERSION } from '../../../package/src/shared/build-dependencies.ts'
test('the managed cache uses the devkit Zig pin',()=>{
  const config = readFileSync(new URL('electrobun.config.ts',import.meta.url),'utf8')
  assert.equal(config.match(/zig:\s*\{\s*version:\s*"([^"]+)"/)?.[1], ZIG_VERSION)
})
test('Zig cache partitions host and compiler without a release tag',()=>{
  const keys = new Set()
  for (const os of ['Linux','macOS','Windows']) for (const arch of ['ARM64','X64']) {
    for (const version of ['0.17.0',ZIG_VERSION]) keys.add(identity(version,os,arch).key)
  }
  assert.equal(keys.size,12)
  assert.equal(identity('0.17.0','Windows','ARM64').relative,'toolchains/zig/0.17.0/windows-arm64')
  assert.throws(()=>identity('../zig','Linux','X64'))
  assert.throws(()=>identity('0.17.0','Linux','ARM'))
})
test('never seed a different compiler or the whole Hutch home',t=>{
  const dir=mkdtempSync(join(tmpdir(),'compiler-'))
  t.after(()=>rmSync(dir,{recursive:true,force:true}))
  mkdirSync(join(dir,'.hutch'))
  const version='0.17.0', relative=identity(version,'macOS','ARM64').relative
  writeFileSync(join(dir,'.hutch/dependencies.lock'),JSON.stringify({objects:[
    {toolchain:'zig',type:'toolchain',relativeRoot:relative,version}
  ]}))
  checkInstall(dir,version,relative)
  assert.throws(()=>checkInstall(dir,'0.16.0',relative))
  assert.throws(()=>checkInstall(dir,version,'.'))
})

test('standalone Zig checks the restored marker and the actual executable', t => {
  const dir = mkdtempSync(join(tmpdir(),'managed zig '))
  t.after(() => rmSync(dir,{recursive:true,force:true}))
  const version = '0.17.0'
  const marker = join(dir,'.hutch-toolchain')
  const expected = join(dir,process.platform === 'win32' ? 'zig.exe' : 'zig')
  assert.throws(() => verifyCompiler(dir,version,() => version), {code:'ENOENT'})
  writeFileSync(marker,'0.16.0')
  assert.throws(() => verifyCompiler(dir,version,() => assert.fail('wrong marker')), /pin mismatch/)
  writeFileSync(marker,version+'\n')
  assert.throws(() => verifyCompiler(dir,version,() => '0.16.0'), /pin mismatch/)
  assert.equal(verifyCompiler(dir,version,binary => {
    assert.equal(binary, expected)
    return version
  }), expected)
})
