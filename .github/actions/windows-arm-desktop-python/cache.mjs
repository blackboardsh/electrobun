import { execFileSync } from 'node:child_process'
import {
  appendFileSync, constants, copyFileSync, lstatSync, mkdirSync, mkdtempSync, renameSync, rmSync,
} from 'node:fs'
import { isAbsolute, join, relative } from 'node:path'

const version = '3.12.10'
const key = 'desktop-windows-11-arm-cpython-x64-' + version + '-v1'
const tar = process.platform === 'win32' ? join(process.env.SystemRoot, 'System32', 'tar.exe') : 'tar'

function occupied(prefix) {
  return ['x64', 'x64.complete'].some(name => lstatSync(join(prefix, name), { throwIfNoEntry: false }))
}

export function plan(env) {
  // Match setup-python's toolcache root, including its agent override.
  const root = env.AGENT_TOOLSDIRECTORY || env.RUNNER_TOOL_CACHE
  if (!root || !isAbsolute(root) || !env.RUNNER_TEMP || !isAbsolute(env.RUNNER_TEMP)) return { version }
  const prefix = join(root, 'Python', version)
  const archive = join(env.RUNNER_TEMP, key + '.tar')
  return { version, prefix, archive, key: occupied(prefix) ? '' : key }
}

function probe(binary) {
  const script = [
    'import ensurepip, pip, ssl, sys, sysconfig, tkinter, venv',
    'window = tkinter.Tk()',
    'window.withdraw()',
    'window.destroy()',
    'print(sys.version.split()[0], sysconfig.get_platform())',
  ].join('\n')
  return execFileSync(binary, ['-I', '-B', '-c', script], { encoding: 'utf8', timeout: 15000 }).trim()
}

function verify(prefix, query) {
  const binary = join(prefix, 'x64', 'python.exe')
  if (!lstatSync(join(prefix, 'x64.complete')).isFile() ||
      !lstatSync(join(prefix, 'x64')).isDirectory() || !lstatSync(binary).isFile()) {
    throw Error('Incomplete x64 Python toolcache entry')
  }
  if (query(binary) !== version + ' win-amd64') throw Error('Unexpected Python version or architecture')
}

export function pack({ prefix, archive }, executable, query = probe) {
  if (!executable || relative(join(prefix, 'x64', 'python.exe'), executable)) {
    throw Error('setup-python did not select the expected x64 interpreter')
  }
  verify(prefix, query)
  // GitHub's Windows workspace and toolcache are on different drives.
  // Keep paths inside the cache relative and exclude the rest of the toolcache.
  execFileSync(tar, ['-cf', archive, '-C', prefix, 'x64', 'x64.complete'], { timeout: 60000 })
}

export function restore({ prefix, archive }, query = probe) {
  if (occupied(prefix)) return false
  mkdirSync(prefix, { recursive: true })
  const staging = mkdtempSync(join(prefix, '.desktop-'))
  try {
    execFileSync(tar, ['-xf', archive, '-C', staging], { timeout: 60000 })
    verify(staging, query)
    if (occupied(prefix)) return false
    // Publish the completion marker last, and only for our own directory.
    renameSync(join(staging, 'x64'), join(prefix, 'x64'))
    try {
      copyFileSync(join(staging, 'x64.complete'), join(prefix, 'x64.complete'), constants.COPYFILE_EXCL)
    } catch (error) {
      renameSync(join(prefix, 'x64'), join(staging, 'x64'))
      throw error
    }
    return true
  } finally {
    rmSync(staging, { recursive: true, force: true, maxRetries: 3 })
  }
}

if (import.meta.main) {
  const env = process.env
  const entry = plan(env)
  switch (process.argv[2]) {
    case 'plan':
      appendFileSync(env.GITHUB_OUTPUT, 'version=' + version + '\n')
      if (entry.key) appendFileSync(env.GITHUB_OUTPUT, 'key=' + entry.key + '\narchive=' + entry.archive + '\n')
      break
    case 'pack':
      if (env.GITHUB_REF !== 'refs/heads/main') throw Error('Only main can seed desktop Python')
      pack(entry, env.PYTHON_EXE)
      break
    case 'restore':
      try {
        if (entry.key && restore(entry)) console.log('Restored verified desktop Python at ' + entry.prefix)
      } catch (error) {
        console.warn('Skipping desktop Python cache, setup-python will install normally:', error.message)
      }
      break
    default:
      throw Error('Expected plan, pack or restore')
  }
}
