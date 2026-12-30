// Run from the checkout on a macOS desktop with native Node 24, Python 3,
// Xcode Command Line Tools and Zig 0.17. Supply the staged SDK shader
// directory as the second argument or generate locally with naga-cli 30.0.2.
//
// ZIG=/path/to/zig NAGA=/path/to/naga node package/scripts/test-spark-updates-macos.mjs /path/to/native/devkit
//
// The trusted local kit supplies Core, launcher, wrapper and guest compiler.
// This checkout supplies the AOT host and helper. Only disposable copies get
// the hidden window, scripted dialog answers and direct launcher dispatch.
// This tests the AppKit action, installed update protocol and state continuity.
// Config parsing, cloud packaging, visible dialog layout, Launch Services,
// signing, notarization and other operating systems have separate gates.
import assert from 'node:assert/strict'
import { execFileSync, spawn } from 'node:child_process'
import { createHash, randomUUID } from 'node:crypto'
import { once } from 'node:events'
import {
  copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync,
  readdirSync, realpathSync, rmSync, writeFileSync,
} from 'node:fs'
import { createServer } from 'node:http'
import { tmpdir } from 'node:os'
import { basename, dirname, join, resolve } from 'node:path'
import { setTimeout as delay } from 'node:timers/promises'
import { fileURLToPath } from 'node:url'
import { zstdCompressSync } from 'node:zlib'
import { bundleSpark } from '../src/hop/native/spark-bundle.mjs'
import { shaders, stageSparkShaders } from './stage-spark-shaders.mjs'

assert.equal(process.platform, 'darwin')
assert.ok(process.argv[2], 'Pass a local, trusted macOS devkit directory')
const kit = realpathSync(process.argv[2])
const read = file => readFileSync(file, 'utf8')
const json = file => JSON.parse(read(file))
const write = (file, value) => writeFileSync(file, JSON.stringify(value))
const { target } = json(join(kit, 'native-devkit.json'))
assert.equal(target.os, 'macos')
assert.equal(target.arch, process.arch)
const scripts = dirname(fileURLToPath(import.meta.url))
const src = resolve(scripts, '../src')
const native = join(src, 'hop/native')
const extractor = join(src, 'extractor')
const zig = process.env.ZIG || 'zig'
const work = mkdtempSync(join(realpathSync(tmpdir()), 'spark-ui-'))
const run = (cmd, args, cwd = work) => execFileSync(cmd, args, { cwd, timeout: 300000, stdio: ['ignore', 'pipe', 'inherit'] })
const sdk = run('xcrun', ['--show-sdk-path']).toString().trim()
const options = ['-OReleaseSmall', '-fstrip', '-lc', '-F' + sdk + '/System/Library/Frameworks', '-L' + sdk + '/usr/lib']
function edit(file, search, replacement) {
  const source = read(file)
  assert.equal(source.split(search).length, 2, 'Expected a unique test seam in ' + basename(file))
  writeFileSync(file, source.replace(search, replacement))
}
function copySources(dir, output) {
  mkdirSync(output, { recursive: true })
  for (const file of readdirSync(dir).filter(f => f.endsWith('.zig') || f === 'rpc.js'))
    copyFileSync(join(dir, file), join(output, file))
}
function prepareMetal(input) {
  if (input === undefined) {
    run('python3', ['shader.py', work], native)
    return
  }
  // Revalidate the same-run SDK shaders against this checkout without
  // regenerating them or writing to the release kit.
  assert.ok(input, 'Expected a staged SDK shader directory')
  const sdk = join(work, 'shader-check')
  mkdirSync(join(sdk, 'ui/render'), { recursive: true })
  mkdirSync(join(sdk, 'spark-native'))
  copyFileSync(join(src, 'ui-core/src/render/ui.wgsl'), join(sdk, 'ui/render/ui.wgsl'))
  for (const [script] of shaders)
    copyFileSync(join(native, script), join(sdk, 'spark-native', script))
  stageSparkShaders(sdk, realpathSync(input))
  copyFileSync(join(sdk, 'spark-native/shaders/ui.inc'), join(work, 'ui.inc'))
}
function buildHelper() {
  const dir = join(work, 'helper')
  copySources(extractor, dir)
  // Launch Services can activate the test app and drop HOME. Use the existing
  // direct launcher branch only in this scratch helper. Keep the actual native
  // update download, preparation, parent wait, installation and rollback code.
  const main = join(dir, 'main.zig')
  const start = read(main).indexOf('fn launchAppliedUpdate(')
  const end = read(main).indexOf('    const launcher_path = try applyUpdateLauncherPath', start)
  assert.ok(start >= 0 && end > start)
  const block = read(main).slice(start, end)
  assert.ok(block.includes('"/usr/bin/open", bundle_path'))
  const at = block.indexOf('    if (builtin.os.tag == .macos)')
  assert.ok(at > 0)
  edit(main, block, block.slice(0, at))
  run('xcrun', ['clang', '-fobjc-arc', '-c', join(extractor, 'macos_uninstall_prompt.m'), '-o', 'prompt.o'])
  run('xcrun', ['clang', '-c', join(extractor, 'update_snapshot_space.c'), '-o', 'space.o'])
  run(zig, ['build-exe', ...options, '-framework', 'AppKit', 'prompt.o', 'space.o',
    '--dep', 'updater_transport', '-Mroot=' + main,
    '-Mupdater_transport=' + join(src, 'core/updater_transport.zig'), '-femit-bin=uninstall'])
}
function buildHost() {
  const host = join(work, 'host')
  copySources(native, host)
  copySources(join(native, 'aot'), join(host, 'aot'))
  copyFileSync(join(src, 'sdks/zig/thunder.zig'), join(host, 'thunder.zig'))
  copyFileSync(join(scripts, 'spark-updates-test.zig'), join(host, 'driver.zig'))
  writeFileSync(join(host, 'options.zig'), 'pub const aot=true; pub const thunder=true; pub const jit=false; pub const component_ui=false;')
  edit(join(host, 'main.zig'), '.hidden = pointer_passthrough,', '.hidden = true, .activate = false,')
  edit(join(host, 'main.zig'), 'try installTray();\n    desktop.didMount();',
    'try installTray();\n    desktop.didMount();\n    @import("driver.zig").start(&core);')
  edit(join(host, 'managed_updates.zig'), 'return core.showMessageBox(', 'return @import("driver.zig").answer(core, ')
  for (const [source, object] of [[join(native, 'thunder.mm'), 'thunder.o'], [join(scripts, 'spark-updates-test.mm'), 'driver.o']])
    run('xcrun', ['clang++', '-std=c++20', '-fobjc-arc', '-fno-cxx-exceptions', '-O2', '-I', work, '-c', source, '-o', object])
  run(zig, ['build-exe', ...options,
    ...['CoreText', 'CoreGraphics', 'CoreFoundation', 'ImageIO', 'Cocoa', 'QuartzCore', 'Metal'].flatMap(f => ['-framework', f]),
    'thunder.o', 'driver.o', '--dep', 'electrobun', '--dep', 'electrobun_ui', '--dep', 'hop_options',
    '-Mroot=' + join(host, 'main.zig'), '-Melectrobun=' + join(src, 'sdks/zig/electrobun.zig'),
    '-Melectrobun_ui=' + join(src, 'ui-core/src/root.zig'), '-Mhop_options=' + join(host, 'options.zig'), '-femit-bin=spark'])
}

const name = 'SparkControls'
const appId = randomUUID()
const identifier = 'dev.electrobun.controls.' + appId
const channel = 'stable'
const prefix = channel + '-macos-' + process.arch + '-'
const base = '/v1/electrobun/apps/' + appId + '/updates/'
const home = join(work, 'home')
const data = join(home, 'Library/Application Support')
const sha = bytes => createHash('sha256').update(bytes).digest('hex')
const storage = join(data, 'Electrobun/Spark', sha(identifier + '\0' + channel))
const events = () => existsSync(join(home, 'events')) ? read(join(home, 'events')).trim().split('\n').map(line => line.split(' ')) : []
const pidGone = pid => {
  try { process.kill(Number(pid), 0); return false } catch (error) { if (error.code !== 'ESRCH') throw error; return true }
}

function bundle(version, hash, managed) {
  const dir = join(work, version)
  const resources = join(dir, 'Resources')
  mkdirSync(resources, { recursive: true })
  // Two distinct starter guests with ordinary local state. Neither guest can
  // request an update, make a network call or approve a restart.
  const action = version === '1.0.0'
    ? 'if (!app.fileExists("saved")) app.writeTextFile("saved", "' + appId + '")'
    : 'if (app.readTextFile("saved") == "' + appId + '") app.writeTextFile("restored", app.BuildConfig.version)'
  writeFileSync(join(dir, 'main.ts'), `import * as app from "electrobun"
export function start(): void {
  app.window("Spark starter")
  ${action}
}
`)
  const wasm = join(resources, 'main.wasm')
  run(process.execPath, [join(kit, 'hop-compiler.mjs'), join(dir, 'main.ts'), wasm])
  const imports = WebAssembly.Module.imports(new WebAssembly.Module(readFileSync(wasm)))
  assert.ok(!imports.some(item => ['updater', 'onQuitRequested', 'httpRequest'].includes(item.name)))
  writeFileSync(join(resources, 'view.html'), '<main>Welcome</main>')
  writeFileSync(join(resources, 'style.css'), '')
  const app = bundleSpark({ devkit: kit, resources, output: dir, name, identifier, version, optimize: 'releaseFast' })
  const contents = join(app, 'Contents')
  const res = join(contents, 'Resources')
  copyFileSync(join(work, 'spark'), join(contents, 'MacOS/spark'))
  copyFileSync(join(work, 'uninstall'), join(res, 'uninstall'))
  const build = join(res, 'build.json')
  write(build, { ...json(build), buildEnvironment: channel, managed, managedUpdateControls: true })
  write(join(res, 'version.json'), { name, displayName: name, identifier, version, channel, hash, managed,
    baseUrl: managed.apiUrl + '/apps/' + appId + '/updates', updateAuthority: 'direct' })
  return app
}

const requests = []
const files = new Map()
let violation, installation
const server = createServer((req, res) => {
  const path = req.url.split('?')[0]
  const file = path.startsWith(base + prefix) ? path.slice((base + prefix).length) : ''
  const decision = events().at(-1)?.[0]
  const id = req.headers['x-electrobun-installation-id']
  const allowed = file === 'update.json' || file === 'checksum.json'
    ? ['check', 'retry', 'recheck', 'download', 'updated'].includes(decision)
    : (file === 'app.tar.zst' || file === 'start123.patch') && decision === 'download'
  if (req.method !== 'GET' || !allowed || !/^[a-f0-9]{32}$/.test(id) || (installation && installation !== id)) {
    violation = Error('Unexpected updater request or installation identity after ' + decision)
    res.writeHead(403).end()
    return
  }
  installation = id
  requests.push([decision, file])
  const bytes = files.get(file)
  if (!bytes) return res.writeHead(404).end()
  res.writeHead(200, { 'Content-Length': bytes.length, 'Content-Type': file.endsWith('.json') ? 'application/json' : 'application/octet-stream' })
  res.end(bytes)
})

async function verify() {
  mkdirSync(data, { recursive: true })
  writeFileSync(join(home, 'permit'), identifier)
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  const managed = { appId, apiUrl: 'http://127.0.0.1:' + server.address().port + '/v1/electrobun' }
  const app = bundle('1.0.0', 'start123', managed)
  const version = '1.0.1', hash = 'next123'
  const next = bundle(version, hash, managed)
  const tar = join(work, 'app.tar')
  execFileSync('tar', ['--format=ustar', '-cf', tar, '-C', dirname(next), basename(next)],
    { env: { PATH: '/usr/bin:/bin', COPYFILE_DISABLE: '1' } })
  const bytes = readFileSync(tar)
  files.set('app.tar.zst', zstdCompressSync(bytes))
  files.set('checksum.json', Buffer.from(JSON.stringify({ hash, tarSize: bytes.length, tarSha256: sha(bytes) })))
  files.set('update.json', Buffer.from(JSON.stringify({ schemaVersion: 1, identifier, version, hash, channel,
    platform: 'macos', arch: process.arch, artifact: { file: prefix + 'app.tar.zst' } })))
  const bin = join(app, 'Contents/MacOS')
  const guest = 'Contents/MacOS/spark-guest.dylib'
  assert.notEqual(sha(readFileSync(join(app, guest))), sha(readFileSync(join(next, guest))))
  const child = spawn(join(bin, 'launcher'), [], { cwd: bin, stdio: 'ignore',
    env: { HOME: home, CFFIXED_USER_HOME: home, PATH: '/usr/bin:/bin', TMPDIR: work } })
  child.on('error', error => { violation = error })
  const deadline = Date.now() + 80000
  let last = 0, completed = false
  while (Date.now() < deadline) {
    const log = events()
    if (last !== log.length) {
      console.log('Menu trace', log.slice(last).map(row => row[0]).join(' '))
      last = log.length
    }
    const root = join(data, identifier, channel)
    if (existsSync(root)) {
      for (const file of readdirSync(root).filter(f => /^\.electrobun-update-[0-9a-f]+\.result\.json$/.test(f))) {
        const result = json(join(root, file))
        if (result.success === true && result.phase === 'complete') {
          assert.equal(result.identifier, identifier)
          assert.equal(result.channel, channel)
          assert.equal(result.version, version)
          assert.equal(result.hash, hash)
          completed = true
        }
        if (result.success === false) throw Error('Helper failed at ' + result.phase + ': ' + result.message)
      }
    }
    if (violation) throw violation
    if (child.signalCode || child.exitCode) throw Error('Starter launcher failed: ' + (child.signalCode || child.exitCode))
    if (completed && log.at(-1)?.[0] === 'current' && child.exitCode === 0 && log.every(([, pid, parent]) => pidGone(pid) && pidGone(parent))) break
    await delay(100)
  }
  const log = events()
  assert.deepEqual(log.map(row => row[0]), [
    'mounted', 'menu', 'check', 'later', 'menu', 'retry', 'download', 'defer', 'menu', 'recheck', 'approve',
    'mounted', 'menu', 'updated', 'current',
  ])
  assert.ok(completed, 'Missing successful native helper receipt')
  assert.equal(child.exitCode, 0)
  assert.ok(log.slice(0, 11).every(([, pid, parent]) => pid === log[0][1] && Number(parent) === child.pid))
  assert.ok(log.slice(11).every(([, pid, parent]) => pid === log[11][1] && pid !== log[0][1] && Number(parent) !== child.pid))
  assert.ok(log.every(([, pid, parent]) => pidGone(pid) && pidGone(parent)))
  assert.deepEqual(requests.filter(([, file]) => file === 'update.json').map(([decision]) => decision), ['check', 'retry', 'recheck', 'updated'])
  assert.ok(requests.some(([, file]) => file === 'checksum.json'))
  assert.equal(requests.filter(([, file]) => file === 'app.tar.zst').length, 1)
  assert.equal(read(join(storage, 'saved')), appId)
  assert.equal(read(join(storage, 'restored')), version)
  assert.equal(sha(readFileSync(join(app, guest))), sha(readFileSync(join(next, guest))))
  assert.equal(json(join(app, 'Contents/Resources/version.json')).hash, hash)
  assert.equal(json(join(app, 'Contents/Resources/build.json')).managedUpdateControls, true)
  console.log('PASS: real managed download, approved restart, replacement guest, preserved app data, identity and Updates menu')
}

try {
  prepareMetal(process.argv[3])
  buildHelper()
  buildHost()
  await verify()
} finally {
  server.close()
  server.closeAllConnections()
  rmSync(work, { recursive: true, force: true })
}
