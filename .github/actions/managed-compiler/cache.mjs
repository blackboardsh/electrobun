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

export function verifyCompiler(directory, version, query = binary =>
  execFileSync(binary, ['version'], {encoding:'utf8'}).trim()) {
  const marker = readFileSync(join(directory,'.hutch-toolchain'),'utf8').trim()
  const binary = join(directory,process.platform==='win32'?'zig.exe':'zig')
  if (marker !== version || query(binary) !== version) throw Error('Compiler pin mismatch')
  return binary
}

const env = process.env
const command = process.argv[2]
if (['plan','verify','activate'].includes(command)) {
  const version = readFileSync(join(import.meta.dirname,'electrobun.config.ts'),'utf8').match(/zig:\s*\{\s*version:\s*"([^"]+)"/)?.[1]
  const {relative,key} = identity(version,env.RUNNER_OS,env.RUNNER_ARCH)
  const path = join(env.HUTCH_HOME || join(homedir(),'.hutch'),relative)
  if (command === 'plan') {
    // Cache the compiler alone. Never overlay a pre-existing managed installation.
    appendFileSync(env.GITHUB_OUTPUT, ['path='+path, 'key='+key, 'present='+existsSync(path),''].join('\n'))
  } else {
    // Restoring the compiler alone intentionally does not restore a project lockfile.
    if (command === 'verify') checkInstall(import.meta.dirname,version,relative)
    const binary = verifyCompiler(path,version)
    if (command === 'activate') {
      appendFileSync(env.GITHUB_PATH, path+'\n')
      appendFileSync(env.GITHUB_ENV, 'ZIG='+binary+'\n')
    }
  }
}
