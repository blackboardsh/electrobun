// Exercise the actual guest -> desktop callback -> Core -> launcher path.
import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { createHash, randomUUID } from 'node:crypto'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync } from 'node:fs'
import { homedir, tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { bundleSpark } from './spark-bundle.mjs'

if (!process.argv[2]) throw Error('Usage: node test-relaunch.mjs <native devkit> [--release-fast]')
const devkit = resolve(process.argv[2])
const identifier = 'org.electrobun.sparkrelaunch.' + randomUUID()
const key = createHash('sha256').update(identifier + '\0dev').digest('hex')
const base = process.platform === 'win32' ? process.env.LOCALAPPDATA
  : process.platform === 'darwin' ? join(homedir(), 'Library', 'Application Support')
  : process.env.XDG_DATA_HOME || join(homedir(), '.local', 'share')
const storage = join(base, 'Electrobun', 'Spark', key)
assert(!existsSync(storage))
const scratch = mkdtempSync(join(tmpdir(), 'Spark relaunch '))
try {
  const resources = join(scratch, 'resources')
  mkdirSync(resources)
  execFileSync(process.execPath, [join(devkit, 'hop-compiler.mjs'),
    join(import.meta.dirname, 'fixture/relaunch/main.ts'), join(resources, 'main.wasm')])
  const optimize = process.argv.includes('--release-fast') ? 'releaseFast' : 'releaseSmall'
  const app = bundleSpark({ devkit, resources, output: scratch, name: 'Spark Relaunch',
    identifier, version: '1.0.0', thunder: false, optimize })
  if (process.platform === 'darwin') execFileSync('codesign', ['--force', '--deep', '-s', '-', app])
  const launcher = process.platform === 'darwin' ? 'Contents/MacOS/launcher'
    : process.platform === 'win32' ? 'bin/launcher.exe' : 'bin/launcher'
  const child = spawnSync(join(app, launcher), [], { timeout: 30000, encoding: 'utf8' })
  assert.ifError(child.error)
  const output = child.stdout + child.stderr
  assert.equal(child.status, 0, output)
  assert.doesNotMatch(output, /\[waitForShutdownComplete\] Timed out/, output)
  assert.equal(readFileSync(join(storage, 'phase'), 'utf8'), 'replacement')
  console.log('Spark passed quit veto, reapproval and replacement primary ownership', optimize)
} finally {
  rmSync(storage, { recursive: true, force: true })
  rmSync(scratch, { recursive: true, force: true })
}
