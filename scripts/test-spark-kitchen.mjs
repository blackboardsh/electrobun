// Smoke-test the compiler, Wasm runner, native wrapper and core about to ship.
// Run in a graphical desktop (Linux CI supplies Xvfb).
import { execFile, execFileSync } from 'node:child_process'
import { testSparkRays } from './test-spark-rays.mjs'
import { copyFileSync, writeFileSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync } from 'node:fs'
import { createServer } from 'node:http'
import { once } from 'node:events'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { promisify } from 'node:util'
import assert from 'node:assert/strict'

const kit = resolve(process.argv[2] || 'package/dist')
const temp = mkdtempSync(join(tmpdir(), 'spark-kitchen-'))
const bin = join(temp, 'bin')
const resources = join(temp, 'Resources')
const suffix = process.platform === 'win32' ? '.exe' : ''
const runner = join(bin, 'hop' + suffix)
const compile = fileURLToPath(new URL('../kitchen/src/spark/compile.mjs', import.meta.url))
let hits = 0
const server = createServer((req, res) => {
  if (req.method !== 'GET' || req.url !== (hits === 0 ? '/ping' : '/ping/passed')) return res.writeHead(404).end()
  hits++
  res.writeHead(200, { 'Content-Type': 'text/plain', Connection: 'close' })
  res.end('spark-ok')
})
try {
  mkdirSync(bin)
  mkdirSync(resources)
  for (const name of readdirSync(kit)) {
    if (name === 'hop' + suffix || /^(?:lib)?(?:NativeWrapper|ElectrobunCore|ElectrobunUI|asar|WebView2Loader)\.(?:dll|dylib|so)$|^lib(?:stdc\+\+\.|gcc_s_|winpthread-)/i.test(name))
      copyFileSync(join(kit, name), join(bin, name))
  }
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  const url = 'http://127.0.0.1:' + server.address().port + '/ping'
  execFileSync(process.execPath, [compile, resources, '--test', '--url', url,
    ...(process.argv.includes('--test-views') ? ['--test-views'] : []),
    '--compiler', join(kit, 'hop-compiler.mjs')], { stdio: 'inherit', timeout: 120000 })
  for (const cpu of [false, true]) {
    const env = { ...process.env }
    if (process.platform === 'linux') {
      env.GDK_BACKEND = 'x11'
      env.LD_LIBRARY_PATH = [bin, env.LD_LIBRARY_PATH].filter(Boolean).join(':')
    }
    if (cpu) env.HOP_FORCE_CPU = '1'
    else delete env.HOP_FORCE_CPU
    hits = 0
    console.log('Spark Kitchen rendering mode:', cpu ? 'forced CPU' : 'automatic')
    const { stdout, stderr } = await promisify(execFile)(runner, ['--kitchen-test'], {
      cwd: bin, env, timeout: 90000, killSignal: 'SIGKILL',
    })
    console.log(stdout, stderr)
    assert.match(stderr, /^Spark guest quit requested\r?$/m)
    assert.equal(hits, 2, 'Kitchen must exercise the HTTP client')
    if (cpu) assert.match(stderr + stdout, /Thunder CPU UI/)
  }
  if (process.argv.includes('--release-fast')) {
    // Exercise the compiler and runner from this target's release devkit,
    // including target library discovery via the real launcher.
    const config = join(temp, 'fast.json')
    const out = join(temp, 'fast')
    const mac = process.platform === 'darwin'
    const name = 'Spark Kitchen'
    writeFileSync(config, JSON.stringify({
      name, identifier: 'dev.electrobun.kitchen.fast', version: '1.0.0', optimize: 'releaseFast',
    }))
    const zig = fileURLToPath(new URL('../package/vendors/zig/zig' + suffix, import.meta.url))
    execFileSync(process.execPath, [join(kit, 'spark-bundle.mjs'), kit, resources, out, config], {
      stdio: 'inherit', timeout: 300000, env: { ...process.env, ZIG: zig },
    })
    const root = join(out, name + (mac ? '.app/Contents' : ''))
    const cwd = join(root, mac ? 'MacOS' : 'bin')
    const ext = mac ? '.dylib' : suffix ? '.dll' : '.so'
    assert.ok(readFileSync(join(cwd, 'spark-guest' + ext)).length)
    assert.ok(!readdirSync(root, { recursive: true }).some(path => path.endsWith('.wasm')))
    hits = 0
    const { stdout, stderr } = await promisify(execFile)(join(cwd, 'launcher' + suffix), [], {
      cwd, timeout: 90000, killSignal: 'SIGKILL',
    })
    console.log(stdout, stderr)
    assert.equal(hits, 2, 'Native Spark Kitchen must complete both HTTP checks')
    console.log('Spark Kitchen releaseFast passed without guest WASM')
  }
  for (const fixture of ['session-check', 'window-check', 'multi-ui-check', 'scenes-check', 'rpc-check', 'tray-check', 'tabs-check', 'web-chrome-check']) {
    if (!process.argv.includes('--' + fixture)) continue
    if (fixture === 'tray-check') {
      const ext = process.platform === 'win32' ? 'ico' : 'png'
      copyFileSync(join(resources, 'icon.' + ext), join(resources, 'app/assets/alternate.' + ext))
    }
    if (fixture === 'rpc-check') copyFileSync(
      fileURLToPath(new URL('../kitchen/src/spark/pages/rpc.html', import.meta.url)),
      join(resources, 'app/views/mainview/rpc.html'),
    )
    const webOnly = fixture === 'web-chrome-check'
    if (webOnly) {
      copyFileSync(join(kit, 'hop-ui' + suffix), join(bin, 'hop-ui' + suffix))
      copyFileSync(fileURLToPath(new URL('../kitchen/src/spark/pages/chrome.html', import.meta.url)),
        join(resources, 'app/views/mainview/chrome.html'))
      for (const tab of ['a', 'b']) writeFileSync(join(resources, 'app/views/mainview/tab-' + tab + '.html'),
        '<!doctype html><body style="background:' + (tab === 'a' ? 'orange' : 'cyan') + '">Tab ' + tab)
    }
    let source = fileURLToPath(new URL('../kitchen/src/spark/' + fixture + '.ts', import.meta.url))
    if (fixture === 'tabs-check') {
      const template = new URL('../templates/spark-multitab-browser/', import.meta.url)
      const app = readFileSync(new URL('main.ts', template), 'utf8')
      const checks = readFileSync(source, 'utf8')
      source = join(temp, 'tabs.ts')
      writeFileSync(source, app.replace('export function start()', 'function interactiveStart()') + '\n' + checks)
      copyFileSync(new URL('artwork.ts', template), join(temp, 'artwork.ts'))
      for (const file of ['view.html', 'style.css']) copyFileSync(new URL(file, template), join(resources, file))
      for (const page of ['left', 'right', 'detail']) writeFileSync(
        join(resources, 'app/views/mainview', page + '.html'),
        '<!doctype html><title>' + page + '</title><h1>' + page + '</h1><input>',
      )
    } else if (webOnly) {
      for (const file of ['view.html', 'style.css']) rmSync(join(resources, file), { force: true })
    } else {
      writeFileSync(join(resources, 'view.html'), '<main>Testing Spark</main>')
      writeFileSync(join(resources, 'style.css'), '')
    }
    execFileSync(process.execPath, [join(kit, 'hop-compiler.mjs'), source,
      join(resources, 'main.wasm')], { stdio: 'inherit', timeout: 120000 })
    const env = { ...process.env, GDK_BACKEND: 'x11', LD_LIBRARY_PATH:
      [bin, process.env.LD_LIBRARY_PATH].filter(Boolean).join(':') }
    const testHit = webOnly && process.platform === 'darwin'
    if (testHit) {
      const dylib = join(temp, 'hit.dylib')
      execFileSync('xcrun', ['clang++', '-std=c++20', '-dynamiclib', '-fobjc-arc',
        '-framework', 'Cocoa', '-framework', 'WebKit',
        fileURLToPath(new URL('../package/src/native/macos/spark_mask_hit_test.mm', import.meta.url)), '-o', dylib])
      env.DYLD_INSERT_LIBRARIES = dylib
    }
    const executable = webOnly ? join(bin, 'hop-ui' + suffix) : runner
    console.log('Spark Kitchen starting', fixture)
    const { stderr } = await promisify(execFile)(executable, ['--kitchen-test'], {
      cwd: bin, env,
      timeout: 45000, killSignal: 'SIGKILL',
    })
    assert.match(stderr, /^Spark guest quit requested\r?$/m)
    if (fixture === 'scenes-check') {
      const cpu = await promisify(execFile)(executable, ['--kitchen-test'], {
        cwd: bin, env: { ...env, HOP_FORCE_CPU: '1' }, timeout: 45000, killSignal: 'SIGKILL',
      })
      assert.match(cpu.stderr, /^Spark guest quit requested\r?$/m)
    }
    if (webOnly) assert.doesNotMatch(stderr, /Thunder CPU UI|Hop ready/)
    if (testHit) for (const state of ['open A', 'closed A', 'open B', 'closed B']) {
      assert.ok(stderr.includes('Spark hit test passed: Web chrome: ' + state + '\n'), stderr)
    }
    console.log(fixture, 'passed')
  }
  if (process.argv.includes('--relaunch-check')) {
    const relaunch = fileURLToPath(new URL('../package/src/hop/native/test-relaunch.mjs', import.meta.url))
    for (const mode of process.argv.includes('--release-fast') ? [[], ['--release-fast']] : [[]]) {
      execFileSync(process.execPath, [relaunch, kit, ...mode], { stdio: 'inherit', timeout: 120000 })
    }
  }
  await testSparkRays({ temp, kit, resources, bin, suffix })
  console.log('Spark Kitchen passed')
} finally {
  server.close()
  server.closeAllConnections()
  rmSync(temp, { recursive: true, force: true, maxRetries: 5 })
}
