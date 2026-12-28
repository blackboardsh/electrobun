// Standalone Windows desktop probe adapted from the managed-smoke harness.
// Run from the product checkout with a pre-staged native Windows kit and CLI.
import assert from 'node:assert/strict'
import { execFileSync, spawn } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { once } from 'node:events'
import { copyFileSync, cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, renameSync, writeFileSync } from 'node:fs'
import { rm } from 'node:fs/promises'
import { createServer } from 'node:net'
import { basename, dirname, isAbsolute, join, resolve } from 'node:path'
import { pathToFileURL } from 'node:url'
import { zstdDecompressSync } from 'node:zlib'

const version = '2.0.9-beta.62'
const source = '2f4a96395af59a530a86f173bc5895f80b59bbb6'
const text = path => readFileSync(path, 'utf8')
const json = path => JSON.parse(text(path))
const save = (path, record) => writeFileSync(path, JSON.stringify(record, null, 2) + '\n')
const local = script => import(pathToFileURL(resolve('package/scripts', script)))
const line = (exe, args, env) => execFileSync(exe, args, { env, encoding: 'utf8', timeout: 15000 }).trim()
async function run(exe, args, cwd, env, timeout) {
  const child = spawn(exe, args, { cwd, env, stdio: 'inherit', timeout, windowsHide: true })
  const [code, signal] = await once(child, 'exit')
  assert.equal(code, 0, basename(exe) + ' failed: ' + (signal ?? code))
}

// Keep the template's actual view, handlers, Thumper scene and frame export.
// Remove every guest tray declaration and action before compiling the Wasm.
function fixture(main) {
  const result = main.replace('tray, trayItem, trayCheckbox,', 'transparent, setTimeout, quit,')
    .replace('  tray("Show Hello Spark")', '  transparent(true)\n  setTimeout("endProbe", 15000)')
    .replace(/^\s*tray(Item|Checkbox)\([^\r\n]+\)\r?$/gm, '')
  assert.match(result, /transparent\(true\)/)
  assert.doesNotMatch(result, /\btray/i)
  return result + '\nexport function endProbe(): void { quit() }\n'
}

// Core derives its install scope from the executable's physical path. Move
// the verified payload intact under the launcher's private LOCALAPPDATA.
function stageInstalledBundle(scratch, bundle, info) {
  const root = join(scratch, 'LOCALAPPDATA', info.identifier, info.channel)
  const installed = join(root, 'app')
  mkdirSync(root, { recursive: true })
  renameSync(bundle, installed)

  // Both files are required to avoid the launcher's legacy-install repair,
  // which would create real shell shortcuts and an uninstall registration.
  copyFileSync(join(installed, 'Resources', 'uninstall'), join(root, 'uninstall.exe'))
  const name = info.displayName ?? info.name
  const shortcut = name + ' (Canary).lnk'
  save(join(root, '.electrobun-uninstall.json'), {
    schema_version: 1, install_nonce: randomUUID().replaceAll('-', ''),
    identifier: info.identifier, name, channel: info.channel, install_root_name: info.channel,
    data_path_versions: [1],
    desktop_shortcut: join(scratch, 'Desktop', shortcut),
    start_menu_shortcut: join(scratch, 'APPDATA', 'Microsoft', 'Windows', 'Start Menu', 'Programs', shortcut)
  })
  return installed
}

async function main(scenario) {
  assert.ok(['prior', 'simulated', 'fixed', 'disabled'].includes(scenario))
  const legacy = scenario === 'prior' || scenario === 'simulated'
  const wantTray = scenario === 'simulated' || scenario === 'fixed'
  const optIn = scenario !== 'disabled'
  const pin = '0.32.0-canary.' + (legacy ? '12' : '13')
  assert.equal(process.platform, 'win32')
  assert.equal(process.env.GITHUB_ACTIONS, 'true', 'Only run on a disposable hosted CI desktop')
  assert.ok(['x64', 'arm64'].includes(process.arch))
  assert.ok(+process.versions.node.split('.')[0] >= 24)
  const cli = process.argv[2] || process.env.HUTCH_BINARY
  assert.ok(cli && isAbsolute(cli) && existsSync(cli), 'Pass an absolute path to the staged Hutch engine')
  const kit = resolve(process.argv[3] || 'package/dist')
  const { verifyArchitectureDevkit } = await local('verify-architecture-devkit.mjs')
  const { nativeSdkEnvironment } = await local('test-native-sdk-architecture.mjs')
  const env = nativeSdkEnvironment(process.env, kit)
  Object.assign(env, { HUTCH_BINARY: cli, HUTCH_ELECTROBUN_TARGET_ARCH: process.arch, DASH_RELEASE_OFFLINE: '1' })
  assert.equal(line(cli, ['--version'], env), pin)
  const head = line('git', ['rev-parse', 'HEAD'], env)
  // A version-only release commit may follow the reviewed product source.
  if (head !== source) {
    assert.equal(json('package/package.json').version, version)
    assert.equal(line('git', ['diff', '--name-only', source, head, '--', 'templates/spark-hello-world',
      'package/scripts/verify-architecture-devkit.mjs', 'package/scripts/test-native-sdk-architecture.mjs',
      'package/src/hop/native', 'package/src/native/win', 'package/src/core', 'package/src/launcher'], env), '')
  }
  const temp = process.env.RUNNER_TEMP
  assert.ok(temp && isAbsolute(temp))
  const scratch = mkdtempSync(join(temp, 'spark-tray-'))
  const report = join(temp, 'spark-tray-live-' + process.arch + '-' + scenario + '.json')
  const observation = join(scratch, 'shell.json')
  const evidence = { source, head, version, hutch: pin, scenario, arch: process.arch, mode: 'releaseSmall',
    session: null, endpointConnections: 0, status: 'failed' }
  // Never serve an update. Observe and reject any attempt to contact the
  // configured endpoint, including one made during a build or on startup.
  const endpoint = createServer(socket => { ++evidence.endpointConnections; socket.destroy() })
  try {
    // Hutch resolves Bun 1.4.4 for build configuration as well as scripts.
    // Verify the exact offline environment before preparing the app.
    evidence.bun = line(cli, ['-e', 'console.log(process.versions.bun)'], env)
    assert.equal(evidence.bun, '1.4.4', 'Unexpected Hutch build runtime')
    const expected = join(scratch, 'expected-package.json')
    // The product commit precedes the version bump. Pin the expected kit
    // independently, without modifying the checked-out package.json.
    save(expected, { version })
    const verified = verifyArchitectureDevkit(kit, { packageJsonPath: expected })
    assert.equal(verified.version, version)
    assert.deepEqual([verified.manifest.target.os, verified.manifest.target.arch], ['win', process.arch])
    endpoint.listen(0, '127.0.0.1')
    await once(endpoint, 'listening')
    const managed = { appId: randomUUID(), apiUrl: 'http://127.0.0.1:' + endpoint.address().port + '/v1/electrobun' }
    const release = { managed, generatePatch: false, updateAuthority: 'direct' }
    const id = 'dev.electrobun.trayci.t' + randomUUID().replaceAll('-', '')
    const app = join(scratch, 'app')
    cpSync(resolve('templates/spark-hello-world'), app, { recursive: true })
    const guest = join(app, 'main.ts')
    writeFileSync(guest, fixture(text(guest)))
    const config = join(app, 'electrobun.config.ts')
    const configSource = text(config).replace('dev.electrobun.spark.hello-world', id)
      .replace('managedUpdateControls: true', 'optimize: "releaseSmall", managedUpdateControls: ' + optIn)
      .replace('build: {', 'release: ' + JSON.stringify(release) + ', build: {')
    assert.ok(configSource.includes(id) && configSource.includes(managed.apiUrl) && configSource.includes('optimize: "releaseSmall"'))
    writeFileSync(config, configSource)
    writeFileSync(join(app, 'hutch.config.ts'), 'export default ' + JSON.stringify({ electrobun: { version } }))
    await run(cli, ['electrobun', 'build', '--env=canary'], app, env, 400000)
    const artifacts = join(app, 'artifacts')
    const manifest = json(join(artifacts, 'canary-win-' + process.arch + '-update.json'))
    assert.equal(manifest.version, '0.0.1')
    const archive = manifest.artifact.file
    assert.ok(basename(archive) === archive && archive.endsWith('.tar.zst'))
    const unpacked = join(scratch, 'payload')
    mkdirSync(unpacked)
    execFileSync('tar.exe', ['-xf', '-'], { cwd: unpacked, timeout: 60000,
      input: zstdDecompressSync(readFileSync(join(artifacts, archive)), { maxOutputLength: 1024 ** 3 }) })
    const builds = readdirSync(unpacked, { recursive: true }).filter(file => /(^|[\\/])Resources[\\/]build\.json$/.test(file))
    assert.equal(builds.length, 1)
    const resources = dirname(join(unpacked, builds[0]))
    const bundle = dirname(resources)
    const build = json(join(resources, 'build.json'))
    const info = json(join(resources, 'version.json'))
    assert.equal(build.mainProcess, 'spark')
    if (build.electrobunVersion !== undefined) assert.equal(build.electrobunVersion, version)
    assert.equal(build.managedUpdateControls, optIn ? true : undefined)
    assert.equal(build.buildEnvironment, 'canary')
    assert.equal(info.channel, 'canary')
    assert.equal(info.identifier, id + '.canary')
    assert.ok(info.hash && info.version)
    // Probe the complete pair of records, not merely the opt-in flag.
    assert.equal(build.updateAuthority, 'direct')
    assert.equal(info.updateAuthority, 'direct')
    assert.equal(info.managed.appId, managed.appId)
    assert.equal(info.managed.apiUrl, managed.apiUrl)
    if (legacy || !optIn) assert.equal(build.managed, undefined)
    else assert.deepEqual(build.managed, managed)
    // A development-only positive control simulates the two missing fields.
    // Never touch the public-kit binaries or the actual fixed package.
    if (scenario === 'simulated') {
      save(join(resources, 'build.json'), { ...build, managed })
      evidence.modifiedFixture = true
    }
    assert.ok(!existsSync(join(bundle, 'bin', 'spark-guest.dll')))
    const wasm = new WebAssembly.Module(readFileSync(join(resources, 'main.wasm')))
    const imports = WebAssembly.Module.imports(wasm).filter(i => i.module === 'hop').map(i => i.name)
    for (const name of ['window', 'transparent', 'scheduleTimer', 'quit']) assert.ok(imports.includes(name), name)
    assert.deepEqual(imports.filter(name => /tray|updater|onQuitRequested|httpRequest/i.test(name)), [])
    assert.ok(WebAssembly.Module.exports(wasm).some(e => e.name === 'endProbe'))
    evidence.verified = { archive, mainProcess: build.mainProcess, guestTrayImports: 0, managed: true, channel: info.channel }
    const installed = stageInstalledBundle(scratch, bundle, info)
    assert.equal(evidence.endpointConnections, 0)
    await run('pwsh.exe', ['-NoLogo', '-NoProfile', '-NonInteractive', '-File', join(import.meta.dirname, 'observe.ps1'),
      '-Bundle', installed, '-Scratch', scratch, '-Report', observation, ...(wantTray ? [] : ['-ExpectAbsent'])], scratch, env, 100000)
    const observed = json(observation)
    assert.equal(observed.status, 'passed')
    assert.ok(observed.frameless && observed.exitCode === 0 && observed.sparkExitCode === 0)
    assert.ok(observed.probes >= 3)
    assert.equal(observed.samples, wantTray ? 3 : 0)
    assert.equal(observed.trayWindow !== null, wantTray)
    assert.equal(evidence.endpointConnections, 0, 'Unexpected request to the managed endpoint')
    evidence.status = 'passed'
  } finally {
    if (endpoint.listening) await new Promise(resolveClose => endpoint.close(resolveClose))
    if (existsSync(observation)) {
      evidence.session = json(observation)
      if (evidence.session.status.startsWith('inconclusive-')) evidence.status = evidence.session.status
    }
    if (evidence.endpointConnections) evidence.status = 'failed'
    save(report, evidence)
    console.log('TRAY_OBSERVATION', JSON.stringify(evidence), report)
    await rm(scratch, { recursive: true, force: true, maxRetries: 8, retryDelay: 300 })
  }
  assert.equal(evidence.status, 'passed')
}
const scenarios = process.env.CHECK_CANDIDATE ? ['fixed', 'disabled'] : ['prior', 'simulated']
for (const scenario of scenarios) await main(scenario)
