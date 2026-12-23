// Published SHA-256 values from https://ziglang.org/download/index.json.
// Cached archives are untrusted until their bytes match the pinned digest.
import { createHash } from 'node:crypto'
import { execFileSync } from 'node:child_process'
import { readFileSync, appendFileSync, existsSync, mkdirSync, mkdtempSync, renameSync, rmSync } from 'node:fs'
import { join,resolve } from 'node:path'
import { pathToFileURL } from 'node:url'
const pins=JSON.parse(readFileSync(new URL('checksums.json',import.meta.url)))

export function archive(version,os,arch) {
  const platform={Linux:'linux',macOS:'macos',Windows:'windows'}[os]
  const machine={X64:'x86_64',ARM64:'aarch64'}[arch]
  const target=machine+'-'+platform
  const digest=pins[version]?.[target]
  if (!digest) return
  const stem='zig-'+target+'-'+version
  const name=stem+(os==='Windows'?'.zip':'.tar.xz')
  return {name,stem,digest,key:'zig-archive-'+digest,url:'https://ziglang.org/download/'+version+'/'+name}
}

export function verify(file,pin) {
  if (createHash('sha256').update(readFileSync(file)).digest('hex')!==pin.digest)
    throw Error('Invalid cached Zig archive '+pin.name)
}
export function unpack(file,pin,root,version) {
  verify(file,pin)
  mkdirSync(root,{recursive:true})
  const temp=mkdtempSync(join(root,'.zig-'))
  const win=process.platform==='win32'
  try {
    execFileSync(win?join(process.env.SystemRoot,'System32','tar.exe'):'tar',['-xf',resolve(file),'-C',temp])
    const dir=join(temp,pin.stem)
    if (execFileSync(join(dir,win?'zig.exe':'zig'),['version'],{encoding:'utf8'}).trim()!==version)
      throw Error('Unexpected Zig version')
    renameSync(dir,join(root,'zig'))
  } finally {
    rmSync(temp,{recursive:true,force:true})
  }
}
// Community mirror listed by Zig. Both sources must match the same
// repository-pinned digest before bytes can be cached or extracted.
export function download(file,pin,run=execFileSync,check=verify) {
  const fetch=(url,seconds)=>{
    run('curl',['--proto','=https','--proto-redir','=https','--connect-timeout','12','--max-time',String(seconds),'-fsSL',url,'-o',file],{stdio:'inherit'})
    check(file,pin)
  }
  try {
    fetch('https://pkg.hexops.org/zig/'+pin.name+'?source=electrobun-ci',90)
  } catch {
    rmSync(file,{force:true})
    console.warn('Zig mirror unavailable or checksum mismatch. Trying ziglang.org.')
    fetch(pin.url,1800)
  }
}

if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href===import.meta.url) {
  const version=readFileSync('package/src/shared/build-dependencies.ts','utf8').match(/ZIG_VERSION\s*=\s*"([^"]+)"/)?.[1]
  const pin=archive(version,process.env.RUNNER_OS,process.env.RUNNER_ARCH)
  const [mode]=process.argv.slice(2)
  const cache='.ci-zig-archive'
  const root='package/vendors'
  if (mode==='plan') {
    if (!pin) console.log('No cache pin for this Zig host. Normal provisioning will run.')
    else if (process.env.SEED==='true' || !existsSync(join(root,'zig')))
      appendFileSync(process.env.GITHUB_OUTPUT,'key='+pin.key+'\n')
  } else if (pin) {
    const file=join(cache,pin.name)
    if (mode==='seed') {
      mkdirSync(cache,{recursive:true})
      download(file,pin)
    } else if (mode==='restore') unpack(file,pin,root,version)
  }
}
