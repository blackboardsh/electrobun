// Native devkit smoke test. The Linux cross-bundle producer and native consumers
// use the same routines, so a consumer never needs to compile or fetch anything.
import { strict as assert } from 'node:assert'
import { execFileSync, spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const app = { name: 'Compact Scene', identifier: 'dev.electrobun.test.scene', version: '0.0.1', treeshake: true }
const modes = ['releaseSmall', 'releaseFast']
const sha = path => createHash('sha256').update(readFileSync(path)).digest('hex')
const native = { darwin: 'macos', linux: 'linux', win32: 'windows' }[process.platform] + '-' + process.arch
function node(...args) {
  execFileSync(process.execPath, args, { stdio: 'inherit', timeout: 180000 })
}

export function compileCompact(host, work) {
  const src = fileURLToPath(new URL('../src/hop/native/fixture/compact/main.ts', import.meta.url))
  const resources = join(work, 'compact-resources')
  mkdirSync(resources)
  writeFileSync(join(resources, 'view.html'), '<gpuview id="scene"></gpuview>\n')
  node(join(host, 'hop-compiler.mjs'), src, join(resources, 'main.wasm'))
  return resources
}

// Real SDK changes can introduce an import even when a starter's own source
// stays unchanged. Check both paths that consume the compiled module: the
// selector invoked by Hutch and the runner copied by the portable bundler.
function checkTemplateHosts(kit, work, os) {
  const templates = fileURLToPath(new URL('../../templates/', import.meta.url))
  const suffix = os === 'windows' ? '.exe' : ''
  const cases = [
    ['spark-bunny', 0, 'spark-compact'],
    ['spark-cursor-bunny', 0, 'spark-compact'],
    ['spark-ui-kitchen-sink', 3, 'hop-ui'],
    ['spark-hello-world', 2, 'hop'],
  ]
  for (const [template, expectedExit, expectedHost] of cases) {
    const src = join(templates, template)
    const dest = join(work, template)
    const res = join(dest, 'Resources')
    mkdirSync(res, { recursive: true })
    for (const file of ['view.html', 'style.css'])
      copyFileSync(join(src, file), join(res, file))
    const wasm = join(res, 'main.wasm')
    node(join(kit, 'hop-compiler.mjs'), join(src, 'main.ts'), wasm)
    const selected = spawnSync(process.execPath, [join(kit, 'spark-treeshake.mjs'), wasm, res],
      { encoding: 'utf8', timeout: 30000 })
    if (selected.error) throw selected.error
    assert.equal(selected.status, expectedExit, template + ': ' + selected.stderr)
    const config = join(dest, 'app.json')
    writeFileSync(config, JSON.stringify(app))
    const { dest: output, bin } = paths(dest, os, 'releaseSmall')
    node(join(kit, 'spark-bundle.mjs'), kit, res, output, config)
    assert.equal(sha(join(bin, 'spark' + suffix)), sha(join(kit, expectedHost + suffix)), template)
    console.log(template, expectedHost)
  }
}

function paths(out, os, optimize) {
  const dest = join(out, 'compact', optimize)
  const root = join(dest, app.name + (os === 'macos' ? '.app/Contents' : ''))
  const bin = join(root, os === 'macos' ? 'MacOS' : 'bin')
  const res = join(root, 'Resources')
  const exe = os === 'windows' ? '.exe' : ''
  const guest = 'spark-guest.' + { macos: 'dylib', linux: 'so', windows: 'dll' }[os]
  return { dest, bin, res, exe, guest }
}

export function bundleCompact(host, kit, resources, out, key) {
  const [os] = key.split('-')
  const config = join(out, 'compact.json')
  mkdirSync(out, { recursive: true })
  const receipt = { wasm: sha(join(resources, 'main.wasm')) }
  for (const optimize of modes) {
    const { dest, exe } = paths(out, os, optimize)
    writeFileSync(config, JSON.stringify({ ...app, optimize }))
    node(join(host, 'spark-bundle.mjs'), kit, resources, dest, config)
    // Tie the actual runner to the compact executable in the verified archive.
    // A full-host fallback on a supported scene must fail acceptance.
    const suffix = (optimize === 'releaseFast' ? '-fast' : '') + exe
    const compact = join(kit, 'spark-compact' + suffix)
    const sceneBytes = statSync(compact).size
    const fullBytes = statSync(join(kit, 'hop' + suffix)).size
    console.log(key, optimize, { sceneBytes, fullBytes })
    assert.ok(sceneBytes < fullBytes, key + ' ' + optimize + ': compact runner must be smaller than the full runner')
    receipt[optimize] = sha(compact)
  }
  rmSync(config)
  return receipt
}

export function launchCompact(out, key, receipt) {
  assert.equal(key, native, 'Run with native Node')
  const [os] = key.split('-')
  for (const optimize of modes) {
    const { bin, res, exe, guest } = paths(out, os, optimize)
    const fast = optimize === 'releaseFast'
    const build = JSON.parse(readFileSync(join(res, 'build.json')))
    assert.equal(build.sparkProfile, 'scene')
    assert.deepEqual(readdirSync(bin).sort(), ['launcher' + exe, 'spark' + exe, ...(fast ? [guest] : [])].sort())
    assert.equal(sha(join(bin, 'spark' + exe)), receipt[optimize])
    const wasm = join(res, 'main.wasm')
    if (fast) {
      assert.throws(() => readFileSync(wasm), { code: 'ENOENT' })
      assert.ok(readFileSync(join(bin, guest)).includes('spark-guest-sha256:' + receipt.wasm), 'Wrong AOT input')
    } else {
      assert.equal(sha(wasm), receipt.wasm)
    }
    for (const cpu of [false, true]) {
      const result = spawnSync(join(bin, 'launcher' + exe), ['--spark-compact-smoke'], {
        cwd: bin, encoding: 'utf8', timeout: 45000, killSignal: 'SIGKILL',
        env: { ...process.env, HOP_FORCE_CPU: cpu ? '1' : '0' },
      })
      const logs = result.stdout + result.stderr
      console.log(key, optimize, cpu ? 'software' : 'automatic', logs)
      if (result.error) throw result.error
      assert.equal(result.status, 0, logs)
      assert.match(logs, /Spark compact smoke: 120 frames, 120 submissions/)
      assert.match(logs, cpu ? /Thunder CPU/ : /Thunder (?:Metal|D3D12|Vulkan|CPU)/)
    }
  }
}

if (process.argv[1] && pathToFileURL(realpathSync(process.argv[1])).href === import.meta.url) {
  assert.ok(process.argv[2], 'Pass the local release devkit directory')
  const kit = resolve(process.argv[2])
  const { target } = JSON.parse(readFileSync(join(kit, 'native-devkit.json')))
  const key = (target.os === 'win' ? 'windows' : target.os) + '-' + target.arch
  assert.equal(key, native, 'Run with a native devkit')
  const work = mkdtempSync(join(tmpdir(), 'spark-compact-'))
  try {
    checkTemplateHosts(kit, work, key.split('-')[0])
    const resources = compileCompact(kit, work)
    launchCompact(work, key, bundleCompact(kit, kit, resources, work, key))
  } finally {
    rmSync(work, { recursive: true, force: true, maxRetries: 5 })
  }
}
