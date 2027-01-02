// Post-publication acceptance. Only the Linux producer gets a compiler.
import { strict as assert } from 'node:assert'
import { execFile, execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { once } from 'node:events'
import { readdirSync, mkdirSync, readFileSync, writeFileSync, mkdtempSync, rmSync, statSync } from 'node:fs'
import { createServer } from 'node:http'
import { tmpdir } from 'node:os'
import { join, resolve, basename } from 'node:path'
import { promisify } from 'node:util'
import { compileCompact, bundleCompact, launchCompact } from '../package/scripts/test-spark-compact.mjs'
import { systemTarBinary } from '../package/scripts/windows-tar.mjs'

const [mode, tag, directory, target] = process.argv.slice(2)
assert.match(tag, /^v\d+\.\d+\.\d+(?:-[a-zA-Z0-9.-]+)?$/)
const version = tag.slice(1)
const targets = ['linux-x64', 'linux-arm64', 'macos-arm64', 'macos-x64', 'windows-x64', 'windows-arm64']
const work = mkdtempSync(join(tmpdir(), 'spark-cross-'))
const dir = resolve(directory)
const app = { name: 'Spark Kitchen', version: '0.0.1', identifier: 'dev.electrobun.kitchen.spark' }
const port = 47931
const sha = file => createHash('sha256').update(readFileSync(file)).digest('hex')
function node(...args) { execFileSync(process.execPath, args, { stdio: 'inherit', timeout: 120000 }) }
function download(name) {
  const file = join(work, name)
  execFileSync('curl', ['--fail', '--silent', '--show-error', '--location', '--retry', '4',
    '--output', file, 'https://github.com/blackboardsh/electrobun/releases/download/' + tag + '/' + name],
    { stdio: 'inherit', timeout: 120000 })
  return file
}
function kitTarget(kit) {
  const { product, target } = JSON.parse(readFileSync(join(kit, 'native-devkit.json')))
  assert.equal(product.version, version)
  return (target.os === 'win' ? 'windows' : target.os) + '-' + target.arch
}
function build() {
  const { product, platforms } = JSON.parse(readFileSync(download('electrobun-artifacts.json')))
  assert.equal(product.version, version)
  const resources = join(work, 'Resources')
  const host = join(work, 'linux-x64')
  const config = join(work, 'app.json')
  mkdirSync(dir, { recursive: true })
  let scene
  for (const key of targets) {
    const kit = join(work, key)
    const { url, sha256, size } = platforms[key].core
    const file = basename(new URL(url).pathname)
    assert.match(file, /^electrobun-core-[a-z0-9-]+\.tar\.gz$/)
    const archive = download(file)
    assert.equal(statSync(archive).size, size)
    assert.equal(sha(archive), sha256)
    mkdirSync(kit)
    execFileSync(systemTarBinary(), ['-xzf', archive, '-C', kit])
    assert.equal(kitTarget(kit), key)
    if (key === 'linux-x64') {
      scene = compileCompact(host, work)
      node('kitchen/src/spark/compile.mjs', resources, '--test', '--url',
        'http://127.0.0.1:' + port + '/ping', '--compiler', join(host, 'hop-compiler.mjs'))
    }
    const out = join(work, 'app-' + key)
    for (const optimize of ['releaseSmall', 'releaseFast']) {
      writeFileSync(config, JSON.stringify({ ...app, optimize }))
      node(join(host, 'spark-bundle.mjs'), kit, resources, join(out, optimize), config)
    }
    const compact = bundleCompact(host, kit, scene, out, key)
    const wasm = sha(join(resources, 'main.wasm'))
    const tar = join(dir, key + '.tar.gz')
    execFileSync(systemTarBinary(), ['-czf', tar, '-C', out, '.'])
    const receipt = { key, tag, wasm, compact, archive: sha(tar), core: sha256 }
    console.log(receipt)
    writeFileSync(join(dir, key + '.json'), JSON.stringify(receipt))
  }
}
async function run() {
  const os = { win32: 'windows', darwin: 'macos', linux: 'linux' }[process.platform]
  assert.equal(target, os + '-' + process.arch, 'Run with a native Node installation')
  const receipt = JSON.parse(readFileSync(join(dir, target + '.json')))
  assert.equal(receipt.tag, tag)
  assert.equal(receipt.key, target)
  const tar = join(dir, target + '.tar.gz')
  assert.equal(sha(tar), receipt.archive)
  execFileSync(systemTarBinary(), ['-xzf', tar, '-C', work])
  for (const optimize of ['releaseSmall', 'releaseFast']) {
    await launch(os, receipt, optimize)
  }
  launchCompact(work, target, receipt.compact)
}
async function launch(os, receipt, optimize) {
  const root = join(work, optimize, app.name + (os === 'macos' ? '.app/Contents' : ''))
  const bin = join(root, os === 'macos' ? 'MacOS' : 'bin')
  const dawn = readdirSync(root, { recursive: true }).filter(file =>
    /^(?:lib)?(?:webgpu_)?dawn(?:[._-]|$)/i.test(basename(file)))
  assert.deepEqual(dawn, [], 'Spark bundles must run without Dawn')
  const module = join(root, 'Resources/main.wasm')
  const guest = join(bin, 'spark-guest.' + ({ macos: 'dylib', windows: 'dll', linux: 'so' })[os])
  if (optimize === 'releaseSmall') {
    assert.equal(sha(module), receipt.wasm)
    assert.throws(() => statSync(guest), { code: 'ENOENT' })
  } else {
    assert.throws(() => statSync(module), { code: 'ENOENT' })
    const library = readFileSync(guest)
    assert.ok(library.includes('spark-guest-sha256:' + receipt.wasm), 'Wrong AOT input')
    assert.ok(!library.includes('w2c_spark_'), 'Unstripped Spark guest symbols')
    if (os === 'linux') assert.ok(!library.includes('.symtab'), 'Unexpected ELF symbol table')
    if (os === 'windows') {
      const pe = library.readUInt32LE(0x3c)
      assert.equal(library.readUInt32LE(pe + 16), 0, 'Unexpected COFF symbols')
    }
  }
  const hits = []
  const server = createServer((req, res) => {
    hits.push([req.method, req.url])
    res.writeHead(200, { 'Content-Type': 'text/plain', Connection: 'close' })
    res.end('spark-ok')
  })
  try {
    server.listen(port, '127.0.0.1')
    await once(server, 'listening')
    const launcher = join(bin, os === 'windows' ? 'launcher.exe' : 'launcher')
    const { stdout, stderr } = await promisify(execFile)(launcher, [], {
      cwd: bin, timeout: 90000, killSignal: 'SIGKILL',
    })
    console.log(stdout, stderr)
    assert.deepEqual(hits, [['GET', '/ping'], ['GET', '/ping/passed']])
    console.log('Cross-bundled Spark Kitchen passed', optimize, receipt)
  } finally {
    const closed = once(server, 'close')
    server.close()
    server.closeAllConnections()
    await closed
  }
}
try {
  if (mode === 'build') build()
  else if (mode === 'run') await run()
  else throw Error('Expected build or run')
} finally {
  rmSync(work, { recursive: true, force: true, maxRetries: 5 })
}
