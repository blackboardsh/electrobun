// Real Spark guest and platform WebView, using the same layout as test-spark-kitchen.
import assert from 'node:assert/strict'
import { execFile } from 'node:child_process'
import { once } from 'node:events'
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:http'
import { createHash, randomUUID } from 'node:crypto'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { parseArgs, promisify } from 'node:util'
import { summarize } from './metrics.mjs'

const { values } = parseArgs({ options: {
  devkit: { type: 'string', default: process.env.HUTCH_ELECTROBUN_DEVKIT_ROOT || 'dist' },
  samples: { type: 'string', default: '30' },
} })
const kit = resolve(values.devkit)
const count = Number(values.samples)
assert.ok(Number.isInteger(count) && count >= 1 && count <= 100, '--samples must be 1–100')
const run = promisify(execFile)
const temp = mkdtempSync(join(tmpdir(), 'spark-ipc-'))
const bin = join(temp, 'bin')
const resources = join(temp, 'Resources')
const views = join(resources, 'app/views/mainview')
const runner = process.platform === 'win32' ? 'hop.exe' : 'hop'
const route = '/' + randomUUID()
let report
const server = createServer((req, res) => {
  if (req.method !== 'POST' || req.url !== route || report !== undefined) return res.writeHead(404).end()
  let body = ''
  req.setEncoding('utf8')
  req.on('data', chunk => {
    body += chunk
    if (body.length > 8192) req.destroy()
  })
  req.on('end', () => {
    report = body
    res.writeHead(200, { Connection: 'close' }).end('ok')
  })
})

try {
  mkdirSync(bin)
  mkdirSync(views, { recursive: true })
  for (const name of readdirSync(kit)) {
    if (name === runner || /^(?:lib)?(?:NativeWrapper|ElectrobunCore|ElectrobunUI|asar|WebView2Loader)\.(?:dll|dylib|so)$|^lib(?:stdc\+\+\.|gcc_s_|winpthread-)/i.test(name))
      copyFileSync(join(kit, name), join(bin, name))
  }
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  const url = 'http://127.0.0.1:' + server.address().port + route
  const fixture = name => readFileSync(new URL(name, import.meta.url), 'utf8')
  writeFileSync(join(resources, 'view.html'), '<main>Testing Spark IPC</main>')
  writeFileSync(join(resources, 'style.css'), '')
  writeFileSync(join(views, 'index.html'), fixture('index.html').replace('__SAMPLES__', String(count)))
  const guest = join(temp, 'guest.ts')
  writeFileSync(guest, fixture('guest.ts').replace('__REPORT_URL__', url))
  await run(process.execPath, [join(kit, 'hop-compiler.mjs'), guest, join(resources, 'main.wasm')], { timeout: 120000 })
  const env = { ...process.env }
  if (process.platform === 'linux') {
    env.GDK_BACKEND = 'x11'
    env.LD_LIBRARY_PATH = [bin, env.LD_LIBRARY_PATH].filter(Boolean).join(':')
  }
  const launchEpochMs = Date.now()
  const { stderr } = await run(join(bin, runner), ['--kitchen-test'], { cwd: bin, env, timeout: 60000, killSignal: 'SIGKILL' })
  assert.match(stderr, /^Spark guest quit requested\r?$/m)
  assert.ok(report, 'Missing WebView measurement report')
  const samples = JSON.parse(report)
  const interactiveMs = samples.interactiveEpochMs - launchEpochMs
  assert.ok(Number.isFinite(interactiveMs) && interactiveMs > 0 && interactiveMs <= 60000, 'Invalid cross-process wall clock')
  delete samples.interactiveEpochMs
  const metrics = summarize(samples, count)
  metrics.runner_to_first_click_reply_ms = interactiveMs
  const binarySha256 = Object.fromEntries(readdirSync(bin, { withFileTypes: true })
    .filter(entry => entry.isFile() && (entry.name === runner || /\.(dll|dylib|so)$/i.test(entry.name)))
    .map(({ name }) => [name, createHash('sha256').update(readFileSync(join(bin, name))).digest('hex')]))
  console.log(JSON.stringify({ metrics, samples, binarySha256, timeUnit: 'us', platform: process.platform, arch: process.arch }))
} finally {
  server.close()
  server.closeAllConnections()
  rmSync(temp, { recursive: true, force: true })
}
