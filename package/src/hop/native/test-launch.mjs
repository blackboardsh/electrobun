// Explicitly target a unique, ad hoc signed app. Register no default handlers.
import assert from 'node:assert/strict'
import { execFile, execFileSync } from 'node:child_process'
import { createHash, randomUUID } from 'node:crypto'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, statSync, rmSync, writeFileSync } from 'node:fs'
import { homedir, tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { promisify } from 'node:util'
import { setTimeout as sleep } from 'node:timers/promises'
import { bundleSpark } from './spark-bundle.mjs'

if (process.platform !== 'darwin') {
  console.log('SKIP: requires macOS LaunchServices')
  process.exit(0)
}
if (!process.argv[2]) throw Error('Usage: node test-launch.mjs <native devkit>')
const devkit = resolve(process.argv[2])
const identifier = 'org.electrobun.sparklaunch.' + randomUUID()
const key = createHash('sha256').update(identifier + '\0dev').digest('hex')
const storage = join(homedir(), 'Library', 'Application Support', 'Electrobun', 'Spark', key)
assert(!existsSync(storage))
const scratch = mkdtempSync(join(tmpdir(), 'Spark launch é '))
const resources = join(scratch, 'resources')
const cwd = join(scratch, 'Forward 雪')
const file = join(scratch, 'File é.txt')
const cold = 'electrobun-test-url://cold?state=a%2Bb'
const warm = 'electrobun-test-url://warm'
const tail = ['--', 'a file', '', 'quote"and\\slash', '🐇']
const read = name => existsSync(join(storage, name)) ? readFileSync(join(storage, name), 'utf8') : ''
// LaunchServices can return decomposed Unicode and a /private prefix.
// Compare filesystem identities without changing the guest payload.
function sameFile(actual, expected) {
  const a = statSync(actual, { bigint: true })
  const b = statSync(expected, { bigint: true })
  assert.deepEqual([a.dev, a.ino], [b.dev, b.ino])
}
async function until(name, predicate) {
  for (let n = 0; n < 120; n++) {
    if (predicate(read(name))) return
    if (read('timeout')) break
    await sleep(100)
  }
  throw Error('Timed out waiting for ' + name)
}
let app
let closed
try {
  mkdirSync(resources)
  mkdirSync(cwd)
  writeFileSync(file, '')
  execFileSync(process.execPath, [join(devkit, 'hop-compiler.mjs'),
    join(import.meta.dirname, 'fixture/launch/main.ts'), join(resources, 'main.wasm')])
  app = bundleSpark({ devkit, resources, output: scratch, name: 'Spark Launch é',
    identifier, version: '1.0.0', thunder: false })
  execFileSync('codesign', ['--force', '--deep', '-s', '-', app])
  closed = promisify(execFile)('open', ['-W', '-g', '-a', app, '-u', cold], { timeout: 30000 })
    .then(() => null, error => error)
  await until('subscription', value => value === '0')
  await until('events', value => value.includes(cold))
  execFileSync('open', ['-g', '-a', app, '-u', warm])
  await until('events', value => value.includes(warm))
  execFileSync('open', ['-g', '-a', app, file])
  await until('events', value => value.includes('file://'))
  // The launcher must replace an inherited directory before changing to MacOS.
  execFileSync(join(app, 'Contents/MacOS/launcher'), tail, {
    cwd, env: { ...process.env, ELECTROBUN_LAUNCH_CWD: scratch }, timeout: 15000,
  })
  await until('finished', value => value === '0,0')
  assert.equal(await closed, null)
  assert.equal(read('timeout'), '')
  assert.equal(read('secondary'), '0')
  const opens = read('events').trim().split('\n').map(line => JSON.parse(line))
  assert.equal(opens.length, 4)
  assert.deepEqual(opens[0], { kind: 'url', url: cold })
  assert.deepEqual(opens[1], { kind: 'url', url: warm })
  assert.equal(opens[2].kind, 'file')
  sameFile(fileURLToPath(opens[2].url), file)
  assert.deepEqual(read('urls').trim().split('\n'), [cold, warm, opens[2].url])
  assert.equal(opens[3].kind, 'second-instance')
  assert.deepEqual(opens[3].argv, tail)
  sameFile(opens[3].cwd, cwd)
  console.log('Spark launch passed cold URL, warm URL, file, legacy delivery and secondary argv/cwd')
} finally {
  await closed
  const register = '/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister'
  if (app && existsSync(register)) execFileSync(register, ['-u', app])
  if (existsSync(storage)) rmSync(storage, { recursive: true })
  rmSync(scratch, { recursive: true })
}
