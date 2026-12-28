import {zstdDecompressSync} from 'node:zlib'
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { cpSync, existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { join, resolve, dirname } from 'node:path'
import { tmpdir } from 'node:os'
import { verifyArchitectureDevkit } from './verify-architecture-devkit.mjs'
import { nativeSdkEnvironment } from './test-native-sdk-architecture.mjs'
import { selectHutchBinary } from './hutch-launcher.mjs'
const pin='0.32.0-canary.13'
const probe=(exe,...args)=>execFileSync(exe,args,{encoding:'utf8',timeout:90000}).trim()
const cli=probe(selectHutchBinary(),'self','path',pin)
assert.equal(probe(cli,'--version'),pin)
const kit=resolve('package/dist')
const {manifest,version}=verifyArchitectureDevkit(kit)
const expected=process.argv[2]
assert.equal(version,expected)
const root=mkdtempSync(join(tmpdir(),'Update controls '))
const env=nativeSdkEnvironment(process.env,kit)
env.HUTCH_BINARY=cli
env.HUTCH_ELECTROBUN_TARGET_ARCH=process.arch
const json=file=>JSON.parse(readFileSync(file,'utf8'))
const {os,arch}=manifest.target
try {
  cpSync(resolve('templates/spark-hello-world'),root,{recursive:true})
  const config=join(root,'electrobun.config.ts')
  const raw=readFileSync(config,'utf8')
  assert.match(raw,/managedUpdateControls: true/)
  writeFileSync(join(root,'hutch.config.ts'),'export default '+JSON.stringify({electrobun:{version}}))
  const managed={appId:'app_fixture', apiUrl:'https://api.example.test/v1/electrobun'}
  for (const [channel,authority,optIn,mode,visible] of [
    ['dev','direct',true,'releaseSmall',false],
    ['canary','direct',true,'releaseSmall',true],
    ['canary','external',true,'releaseSmall',false],
    ['canary','none',true,'releaseSmall',false],
    ['canary','direct',false,'releaseSmall',false],
    ['canary','direct',true,'releaseFast',true],
  ]) {
    const release={managed,generatePatch:false,updateAuthority:authority}
    const source=raw.replace('managedUpdateControls: true','optimize: '+JSON.stringify(mode)+', managedUpdateControls: '+optIn)
      .replace('build: {','release: '+JSON.stringify(release)+', build: { mac: {bundleMode: "expanded", createDmg:false, codesign:false, notarize:false},')
    writeFileSync(config,source)
    execFileSync(cli,['electrobun','build','--env='+channel],{cwd:root,env,stdio:'inherit',timeout:400000})
    let folder=join(root,'build',channel+'-'+os+'-'+arch)
    if (channel !== 'dev') {
      const artifacts=join(root,'artifacts')
      const tag=channel+'-'+os+'-'+arch
      const manifest=json(join(artifacts,tag+'-update.json'))
      const archive=manifest.artifact.file
      assert.ok(archive.endsWith('.tar.zst'))
      const payload=zstdDecompressSync(readFileSync(join(artifacts,archive)),{maxOutputLength:1024**3})
      folder=mkdtempSync(join(root,'unpacked-'))
      execFileSync('tar',['-xf','-'],{cwd:folder,input:payload,maxBuffer:1024**2})
    }
    const paths=readdirSync(folder,{recursive:true}).filter(file=>/(^|[\\/])Resources[\\/]build\.json$/.test(file))
    assert.equal(paths.length,1,JSON.stringify(readdirSync(folder)))
    const file=join(folder,paths[0])
    const build=json(file)
    assert.equal(build.mainProcess,'spark')
    assert.equal(build.managedUpdateControls,visible?true:undefined)
    assert.equal(build.buildEnvironment,channel)
    assert.equal(build.updateAuthority,authority)
    if (visible) assert.deepEqual(build.managed,managed)
    else assert.equal(build.managed,undefined)
    if (channel!=='dev') {
      const versionInfo=json(join(dirname(file),'version.json'))
      assert.equal(versionInfo.channel,channel)
      assert.equal(versionInfo.managed.appId, managed.appId)
      assert.equal(versionInfo.managed.apiUrl, managed.apiUrl)
      if (visible) {
        assert.equal(versionInfo.managed.appId, build.managed.appId)
        assert.equal(versionInfo.managed.apiUrl, build.managed.apiUrl)
        assert.equal(versionInfo.channel,build.buildEnvironment)
      }
      assert.equal(versionInfo.updateAuthority||'direct',authority)
      const update=join(root,'artifacts',channel+'-'+os+'-'+arch+'-update.json')
      assert.ok(existsSync(update),update)
      assert.equal(json(update).version,'0.0.1')
    }
    console.log('PAIRED_UPDATES',pin,version,os,arch,channel,authority,optIn,mode,visible)
  }
} finally { rmSync(root,{recursive:true,force:true,maxRetries:6,retryDelay:250}) }
