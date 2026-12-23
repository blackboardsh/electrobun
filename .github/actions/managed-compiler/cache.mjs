import { readFileSync, existsSync, appendFileSync } from 'node:fs'
import { join } from 'node:path'
import { homedir } from 'node:os'
import { execFileSync } from 'node:child_process'

export function identity(version, os, arch) {
  if (!/^\d+\.\d+\.\d+$/.test(version)) throw Error('Expected a pinned Zig version')
  const platform = {macOS:'macos', Windows:'windows', Linux:'linux'}[os]
  if (!platform || !['ARM64','X64'].includes(arch)) throw Error('Unsupported Zig host')
  const host = platform + '-' + arch.toLowerCase()
  const relative = 'toolchains/zig/' + version + '/' + host
  return {relative, key:'hutch-zig-v1-' + host + '-' + version}
}

export function checkInstall(directory, version, relative) {
  const lock = JSON.parse(readFileSync(join(directory,'.hutch/dependencies.lock')))
  if (!lock.objects.some(x => x.type==='toolchain' && x.toolchain==='zig' &&
      x.version===version && x.relativeRoot===relative)) throw Error('Expected a managed Zig install')
}

const env = process.env
if (process.argv[2] === 'plan' || process.argv[2] === 'verify') {
  const version = readFileSync(join(import.meta.dirname,'electrobun.config.ts'),'utf8').match(/zig:\s*\{\s*version:\s*"([^"]+)"/)?.[1]
  const {relative,key} = identity(version,env.RUNNER_OS,env.RUNNER_ARCH)
  const path = join(env.HUTCH_HOME || join(homedir(),'.hutch'),relative)
  if (process.argv[2] === 'plan') {
    // Cache the compiler alone. Never overlay a pre-existing managed installation.
    appendFileSync(env.GITHUB_OUTPUT, ['path='+path, 'key='+key, 'present='+existsSync(path),''].join('\n'))
  } else {
    checkInstall(import.meta.dirname,version,relative)
    const marker = readFileSync(join(path,'.hutch-toolchain'),'utf8').trim()
    const binary = join(path,process.platform==='win32'?'zig.exe':'zig')
    if (marker!==version || execFileSync(binary,['version'],{encoding:'utf8'}).trim()!==version) throw Error('Compiler pin mismatch')
  }
}
