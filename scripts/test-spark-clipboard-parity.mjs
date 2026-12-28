// Opt-in diagnostic for a disposable hosted desktop. Overwrites its clipboard.
// node scripts/test-spark-clipboard-parity.mjs package/dist [--release-fast]
import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { createHash, randomUUID } from 'node:crypto'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { homedir, tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { pathToFileURL } from 'node:url'

const [dir, ...flags] = process.argv.slice(2)
if (!dir || flags.some(flag => flag !== '--release-fast'))
  throw Error('Usage: node scripts/test-spark-clipboard-parity.mjs <devkit> [--release-fast]')
if (process.env.CI !== 'true') throw Error('This clipboard diagnostic requires a disposable CI desktop')
const devkit = resolve(dir)
const { bundleSpark } = await import(pathToFileURL(join(devkit, 'spark-bundle.mjs')))
const mac = process.platform === 'darwin'
const win = process.platform === 'win32'
const data = win ? process.env.LOCALAPPDATA : mac ? join(homedir(), 'Library', 'Application Support')
  : process.env.XDG_DATA_HOME || join(homedir(), '.local', 'share')
const scratch = mkdtempSync(join(tmpdir(), 'spark-clipboard-'))
const resources = join(scratch, 'Resources')
const source = Buffer.from('89504e470d0a1a0a0000000d4948445200000002000000010806000000f4227f8a0000000e49444154789c63f8cfc00042ff010ff903fd851199760000000049454e44ae426082', 'hex')

function check(optimize) {
  const identifier = 'dev.electrobun.sparkclipboard.' + randomUUID()
  const key = createHash('sha256').update(identifier + '\0dev').digest('hex')
  const storage = join(data, 'Electrobun', 'Spark', key)
  assert(!existsSync(storage))
  try {
    const app = bundleSpark({ devkit, resources, output: join(scratch, optimize), optimize,
      identifier, name: 'Spark Clipboard', version: '1.0.0' })
    if (mac) execFileSync('codesign', ['--force', '--deep', '-s', '-', app])
    const bin = join(app, mac ? 'Contents/MacOS' : 'bin')
    const env = { ...process.env, HOP_FORCE_CPU: '1' }
    if (process.platform === 'linux') {
      env.GDK_BACKEND = 'x11'
      env.LD_LIBRARY_PATH = [bin, env.LD_LIBRARY_PATH].filter(Boolean).join(':')
    }
    const child = spawnSync(join(bin, win ? 'launcher.exe' : 'launcher'), [], {
      cwd: bin, env, encoding: 'utf8', timeout: 45000, killSignal: 'SIGKILL',
    })
    if (child.stdout) console.log(child.stdout.trimEnd())
    if (child.stderr) console.error(child.stderr.trimEnd())
    const result = join(storage, 'returned.png')
    if (existsSync(result)) {
      const png = readFileSync(result)
      assert.equal(png.readUInt32BE(16), 2)
      assert.equal(png.readUInt32BE(20), 1)
      console.log('EB_PNG spark ' + png.toString('hex'))
    }
    assert.ifError(child.error)
    assert.equal(child.status, 0, 'Spark launcher failed')
    const report = join(storage, 'status')
    assert(existsSync(report), 'Spark guest did not complete its ready callback')
    const status = readFileSync(report, 'utf8')
    assert.match(status, /^ok \d+(?:\.\d+)?x\d+(?:\.\d+)?$/)
    assert(existsSync(result), 'Spark did not save the clipboard image')
    console.log('Spark', optimize, 'content bounds', status.slice(3))
  } finally {
    rmSync(storage, { recursive: true, force: true, maxRetries: 5 })
  }
}

try {
  assert.equal(source.length, 71)
  mkdirSync(join(resources, 'app/assets'), { recursive: true })
  writeFileSync(join(resources, 'app/assets/red-blue.png'), source)
  writeFileSync(join(resources, 'view.html'), '<main>Spark clipboard diagnostic</main>')
  writeFileSync(join(resources, 'style.css'), '')
  const entry = join(import.meta.dirname, 'fixtures/spark-clipboard-parity/main.ts')
  execFileSync(process.execPath, [join(devkit, 'hop-compiler.mjs'), entry, join(resources, 'main.wasm')], {
    stdio: 'inherit', timeout: 120000,
  })
  const modes = flags.includes('--release-fast') ? ['releaseSmall', 'releaseFast'] : ['releaseSmall']
  for (const mode of modes) {
    console.log('Spark clipboard diagnostic', mode)
    try {
      check(mode)
    } catch (error) {
      console.error(mode, error)
      process.exitCode = 1
    }
  }
} finally {
  rmSync(scratch, { recursive: true, force: true, maxRetries: 5 })
}
