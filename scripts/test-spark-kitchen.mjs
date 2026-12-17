// Smoke-test the compiler, Wasm runner, native wrapper and core about to ship.
// Run in a graphical desktop (Linux CI supplies Xvfb).
import { execFile, execFileSync } from 'node:child_process'
import { copyFileSync, writeFileSync, mkdirSync, mkdtempSync, readdirSync, rmSync } from 'node:fs'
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
  for (const fixture of ['session-check', 'window-check', 'multi-ui-check', 'rpc-check']) {
    if (!process.argv.includes('--' + fixture)) continue
    if (fixture === 'rpc-check') copyFileSync(
      fileURLToPath(new URL('../kitchen/src/spark/pages/rpc.html', import.meta.url)),
      join(resources, 'app/views/mainview/rpc.html'),
    )
    const source = fileURLToPath(new URL('../kitchen/src/spark/' + fixture + '.ts', import.meta.url))
    execFileSync(process.execPath, [join(kit, 'hop-compiler.mjs'), source,
      join(resources, 'main.wasm')], { stdio: 'inherit', timeout: 120000 })
    writeFileSync(join(resources, 'view.html'), '<main>Testing Spark</main>')
    writeFileSync(join(resources, 'style.css'), '')
    const { stderr } = await promisify(execFile)(runner, ['--kitchen-test'], {
      cwd: bin, env: { ...process.env, GDK_BACKEND: 'x11', LD_LIBRARY_PATH:
        [bin, process.env.LD_LIBRARY_PATH].filter(Boolean).join(':') },
      timeout: 45000, killSignal: 'SIGKILL',
    })
    assert.match(stderr, /^Spark guest quit requested\r?$/m)
    console.log(fixture, 'passed')
  }
  console.log('Spark Kitchen passed')
} finally {
  server.close()
  server.closeAllConnections()
  rmSync(temp, { recursive: true, force: true, maxRetries: 5 })
}
