import test from 'node:test'
import assert from 'node:assert/strict'
import { identity, checkInstall } from './cache.mjs'
import { mkdirSync, mkdtempSync, writeFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
test('Zig cache partitions host and compiler without a release tag',()=>{
  const keys = new Set()
  for (const os of ['Linux','macOS','Windows']) for (const arch of ['ARM64','X64']) {
    for (const version of ['0.17.0','0.18.0']) keys.add(identity(version,os,arch).key)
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
