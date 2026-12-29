import assert from 'node:assert/strict'
import {execFileSync} from 'node:child_process'
import {realpathSync, copyFileSync, mkdtempSync, mkdirSync, rmSync, statSync} from 'node:fs'
import {tmpdir} from 'node:os'
import {join} from 'node:path'

const root=mkdtempSync(join(tmpdir(),'Bun AOT 雪 '))
const runner=process.argv[2]==='runner'
try {
  const folder=join(root,'BunProbe-dev','bin')
  const exe=join(folder,'bun.exe'),other=join(folder,'other.exe')
  mkdirSync(folder,{recursive:true})
  copyFileSync(process.execPath,exe)
  copyFileSync(exe,other)
  const native=realpathSync.native(exe)
  const actual=execFileSync(native,['-p','process.execPath'],{encoding:'utf8'}).trim()
  const a=statSync(actual,{bigint:true}),b=statSync(exe,{bigint:true})
  assert.notEqual(a.ino,0n)
  assert.equal(a.ino,b.ino)
  assert.equal(a.dev,b.dev)
  assert.equal(realpathSync.native(actual),realpathSync.native(exe))
  assert.notEqual(realpathSync.native(actual),realpathSync.native(other))
  const mismatch=realpathSync(actual)!==realpathSync(exe)
  console.log({temp:tmpdir(),actual,exe,originalMismatch:mismatch})
  if(runner) {
    assert.equal(tmpdir(),process.env.RUNNER_TEMP)
    assert.equal(mismatch,false)
  } else if (process.arch==='x64'&&/RUNNER~1/i.test(tmpdir())) {
    assert.ok(mismatch)
  }
  console.log('PASS: verified native identity, negative control and temporary root')
} finally {rmSync(root,{recursive:true,force:true,maxRetries:4})}

