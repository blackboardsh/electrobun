// Run from a beta.60 checkout with its native devkit extracted into package/dist.
// Each parent is built once. Both launches use the same packaged app and reader.
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { createHash, randomUUID } from 'node:crypto'
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { homedir, tmpdir } from 'node:os'
import { basename, dirname, isAbsolute, join, resolve } from 'node:path'
import { parseArgs } from 'node:util'
import { selectHutchBinary } from '../hutch-launcher.mjs'
import { macosZigTarget } from '../macos-release.js'
import { nativeSdkEnvironment, runNativeSdkCommand, verifyNativeSdkReleaseCore } from '../test-native-sdk-architecture.mjs'
import { verifyArchitectureDevkit, verifyNativeBinaries } from '../verify-architecture-devkit.mjs'
import { bundlePaths, verifyBundle } from '../../src/hop/native/test-sidecars.mjs'

const fixtures = import.meta.dirname
const pkg = resolve(fixtures, '../..')
const source = join(pkg, 'src')
const devkit = join(pkg, 'dist')
const win = process.platform === 'win32'
const mac = process.platform === 'darwin'
const exe = win ? '.exe' : ''
const reader = 'reader' + exe
const json = file => JSON.parse(readFileSync(file, 'utf8'))
const hash = file => createHash('sha256').update(readFileSync(file)).digest('hex')
const target = { platform: process.platform, arch: process.arch }
const supported = win && process.arch === 'arm64' ? ['zig', 'rust', 'go'] : ['zig', 'rust', 'go', 'odin']
const native = new Set(supported)
const modes = { sparkSmall: 'releaseSmall', sparkFast: 'releaseFast' }
supported.push('bun', 'cottontail', ...Object.keys(modes))
const { values } = parseArgs({ options: { only: { type: 'string' } } })
const parents = values.only === undefined ? supported : values.only.split(',')
assert.ok(parents.every(name => supported.includes(name)) && new Set(parents).size === parents.length,
  'Expected distinct supported SDKs from ' + supported.join(','))

const diagnostics = mkdtempSync(join(process.env.RUNNER_TEMP || tmpdir(), 'packaged-parents-'))
console.log('Diagnostics', diagnostics)
const summary = {
  target, supported, selected: parents, fullMatrixForTarget: parents.length === supported.length,
  status: 'running', startedAt: new Date().toISOString(), cases: [],
}
const save = () => writeFileSync(join(diagnostics, 'summary.json'), JSON.stringify(summary, null, 2) + '\n')
save()

function probe(command, args) {
  return execFileSync(command, args, { encoding: 'utf8', timeout: 60_000 }).trim()
}

async function run(command, args, cwd, env, label, timeoutMs) {
  const log = join(diagnostics, label + '.log')
  const result = await runNativeSdkCommand(command, args, { cwd, env, log, timeoutMs })
  assert.equal(result.signal, null, label + ' terminated by signal, see ' + log)
  assert.equal(result.exitCode, 0, label + ' failed, see ' + log)
  assert.doesNotMatch(result.output, /\[waitForShutdownComplete\] Timed out/)
  return result
}

function writeProject(root, sdk, version, identifier) {
  const cwd = mkdtempSync(join(root, sdk + ' '))
  const vendor = 'Vendor 名'
  mkdirSync(join(cwd, vendor))
  copyFileSync(join(root, reader), join(cwd, vendor, reader))
  for (const file of ['icon.png', 'icon.ico']) copyFileSync(join(source, 'sdks/hop/starter', file), join(cwd, file))
  const build = {
    mainProcess: sdk,
    sidecars: { reader: { root: vendor, binary: reader, launch: { allowArgs: true, env: ['READER_MODE'] } } },
    mac: { bundleMode: 'expanded', createDmg: false, codesign: true, notarize: false },
  }
  const dir = join(cwd, 'src', sdk)
  mkdirSync(dir, { recursive: true })
  if (modes[sdk]) {
    build.mainProcess = 'spark'
    build.spark = { entrypoint: 'main.ts', optimize: modes[sdk] }
    writeFileSync(join(cwd, 'view.html'), '<body></body>')
    writeFileSync(join(cwd, 'style.css'), '')
    copyFileSync(join(fixtures, 'guest.ts'), join(cwd, 'main.ts'))
  } else if (sdk === 'bun' || sdk === 'cottontail') {
    build[sdk] = { entrypoint: 'tests/main.ts' }
    mkdirSync(join(cwd, 'tests'))
    copyFileSync(join(source, 'sdks/main/__tests__/sidecar.app.ts'), join(cwd, 'tests/main.ts'))
    writeFileSync(join(cwd, 'index.ts'), 'export * from "electrobun/main"\n')
  } else if (sdk === 'odin') {
    // Reuse the SDK's worker, including the 32 MiB backpressure fixture.
    const smoke = readFileSync(join(source, 'sdks/odin/sidecar_smoke/main.odin'), 'utf8')
    assert.match(smoke, /import eb "\.\."/)
    writeFileSync(join(dir, 'main.odin'), smoke.replace('import eb ".."', 'import eb "electrobun_sdk:electrobun"'))
    build.odin = { entrypoint: 'src/odin/main.odin' }
  } else if (sdk === 'go') {
    copyFileSync(join(fixtures, 'main.go'), join(dir, 'main.go'))
    writeFileSync(join(cwd, 'go.mod'),
      'module parent.electrobun.dev\n\ngo 1.26.0\n\nrequire electrobun v0.0.0\n\nreplace electrobun => ./.hutch/devkit/go-sdk\n')
    build.go = { package: './src/go' }
  } else if (sdk === 'rust') {
    copyFileSync(join(fixtures, 'main.rs'), join(dir, 'main.rs'))
    writeFileSync(join(cwd, 'Cargo.toml'), [
      '[package]', 'name = "sidecar-parent"', 'version = "0.0.1"', 'edition = "2021"', 'publish = false',
      '[[bin]]', 'name = "main"', 'path = "src/rust/main.rs"',
      '[dependencies]', 'electrobun = { path = ".hutch/devkit/rust-sdk" }', '',
    ].join('\n'))
    const locked = readFileSync(join(pkg, '..', 'templates', 'rust-flock-wgpu', 'Cargo.lock'), 'utf8')
    assert.ok(locked.includes('name = "rust-flock-wgpu"') && locked.includes('version = "' + version + '"'))
    writeFileSync(join(cwd, 'Cargo.lock'), locked.replace('name = "rust-flock-wgpu"', 'name = "sidecar-parent"'))
    build.rust = { manifest: 'Cargo.toml', binary: 'main' }
  } else {
    copyFileSync(join(fixtures, 'main.zig'), join(dir, 'main.zig'))
    copyFileSync(join(pkg, 'test-apps/updater-lifecycle-native/build.zig'), join(cwd, 'build.zig'))
  }
  const config = {
    app: { name: 'Sidecar Probe', identifier, version: '0.0.1' },
    release: { generatePatch: false }, build,
  }
  writeFileSync(join(cwd, 'electrobun.config.ts'), 'export default ' + JSON.stringify(config))
  writeFileSync(join(cwd, 'hutch.config.ts'), 'export default ' + JSON.stringify({ electrobun: { version } }))
  return cwd
}

function checkBundle(cwd, sdk, manifest, result) {
  const paths = bundlePaths(cwd, manifest.target)
  verifyBundle(paths, manifest.target, undefined, manifest.sidecarOwnerVersion)
  const meta = json(join(paths.resources, 'build.json'))
  assert.equal(meta.mainProcess, modes[sdk] ? 'spark' : sdk)
  const entry = native.has(sdk) ? join(paths.bin, 'main' + exe) : paths.launcher
  if (native.has(sdk)) result.coreSha256 = verifyNativeSdkReleaseCore(entry, devkit, manifest).sha256
  if (modes[sdk]) {
    assert.equal(existsSync(join(paths.resources, 'main.wasm')), sdk === 'sparkSmall')
    assert.equal(existsSync(paths.guest), sdk === 'sparkFast')
  }
  // Cottontail links from MacOS to its bytecode under Contents/Resources.
  // Traverse the entire app and keep all linked targets under that root.
  const binaryCheck = verifyNativeBinaries(mac ? paths.app : paths.bin, {
    ...target, requiredPaths: [...new Set([basename(entry), basename(paths.launcher), basename(paths.supervisor)])]
      .map(name => mac ? 'Contents/MacOS/' + name : name),
  })
  result.nativeBinaryCount = binaryCheck.count
  const declared = json(join(paths.sidecars, 'sidecars.json')).sidecars.reader
  assert.deepEqual(declared.launch, { allowArgs: true, env: ['READER_MODE'] })
  verifyNativeBinaries(paths.sidecars, { ...target, requiredPaths: [declared.executable] })
  const packagedReader = join(paths.sidecars, declared.executable)
  result.readerSha256 = hash(packagedReader)
  if (mac) {
    // Signing a nested executable can change its bytes.
    if (modes[sdk]) probe('codesign', ['--verify', '--strict', '--deep', paths.app])
    probe('codesign', ['--verify', '--strict', packagedReader])
  } else {
    assert.equal(result.readerSha256, summary.readerSha256)
  }
  return paths.launcher
}

async function main() {
  const { manifest, version } = verifyArchitectureDevkit(devkit, target)
  assert.equal(version, '2.0.9-beta.59')
  assert.equal(manifest.sidecarOwnerVersion, undefined)
  summary.version = version
  summary.manifestSha256 = hash(join(devkit, 'native-devkit.json'))
  const pinned = process.env.EXPECTED_HUTCH_VERSION || '0.32.0-canary.10'
  const hutch = probe(selectHutchBinary(), ['self', 'path', pinned])
  summary.hutch = probe(hutch, ['--version'])
  assert.equal(summary.hutch, pinned)
  const zigName = process.env.ZIG || 'zig'
  const zig = isAbsolute(zigName) || !/[\\/]/.test(zigName) ? zigName : resolve(zigName)
  summary.zig = probe(zig, ['version'])
  assert.equal(summary.zig, manifest.toolchains.zig.defaultVersion)
  const env = nativeSdkEnvironment(process.env, devkit)
  env.HUTCH_BINARY = hutch
  env.HUTCH_ELECTROBUN_TARGET_ARCH = process.arch
  if (env.ZIG) env.ZIG = zig
  const root = mkdtempSync(join(tmpdir(), 'Native parents control '))
  try {
    const args = ['build-exe', join(source, 'core/sidecar_fixture.zig'), '-lc', '-OReleaseSmall',
      ...(mac ? ['-target', macosZigTarget(process.arch)] : []), '-femit-bin=' + reader]
    const compile = await run(zig, args, root, env, 'reader', 300_000)
    summary.readerBuildMs = compile.durationMs
    summary.readerSha256 = hash(join(root, reader))
    save()
    for (const sdk of parents) {
      const result = { sdk, status: 'running', runs: [] }
      summary.cases.push(result)
      save()
      const identifier = 'org.electrobun.parent.' + randomUUID()
      const key = createHash('sha256').update(identifier + '\0dev').digest('hex')
      const base = win ? process.env.LOCALAPPDATA : mac ? join(homedir(), 'Library', 'Application Support')
        : process.env.XDG_DATA_HOME || join(homedir(), '.local', 'share')
      const storage = modes[sdk] && join(base, 'Electrobun', 'Spark', key)
      if (storage) assert(!existsSync(storage))
      let cwd
      try {
        cwd = writeProject(root, sdk, version, identifier)
        const build = await run(hutch, ['electrobun', 'build', '--env=dev'], cwd, env, sdk + '-build', 25 * 60_000)
        result.buildMs = build.durationMs
        const launcher = checkBundle(cwd, sdk, manifest, result)
        const marker = sdk === 'odin' ? 'Odin sidecar smoke passed' : native.has(sdk)
          ? 'PASS packaged-parent ' + sdk : modes[sdk] ? 'pass' : 'PASS sidecar echo and cancellation (262151 bytes)'
        for (const phase of ['launch', 'restart']) {
          const runResult = await run(launcher, [], dirname(launcher), env, sdk + '-' + phase, 60_000)
          if (storage) {
            const failure = join(storage, 'failure')
            if (existsSync(failure)) throw Error(sdk + ' failed: ' + readFileSync(failure, 'utf8'))
            const resultFile = join(storage, 'result')
            assert.equal(readFileSync(resultFile, 'utf8'), marker)
            rmSync(resultFile)
          } else {
            assert.equal(runResult.output.split(marker).length, 2, sdk + ' ' + phase + ' must emit exactly one ' + marker)
          }
          result.runs.push({ phase, marker, exitCode: runResult.exitCode, durationMs: runResult.durationMs })
          save()
        }
        result.status = 'passed'
      } catch (error) {
        result.status = 'failed'
        result.error = error.stack || String(error)
        console.error(sdk, result.error)
      } finally {
        save()
        if (storage) rmSync(storage, { recursive: true, force: true, maxRetries: 6, retryDelay: 250 })
        if (cwd) rmSync(cwd, { recursive: true, force: true, maxRetries: 6, retryDelay: 250 })
      }
    }
    const failed = summary.cases.filter(c => c.status !== 'passed').map(c => c.sdk)
    assert.deepEqual(failed, [], 'Packaged parent failures: ' + failed.join(', '))
    assert.equal(summary.cases.length, parents.length)
    console.log('All selected native parents passed both launches', parents)
  } finally {
    rmSync(root, { recursive: true, force: true, maxRetries: 6, retryDelay: 250 })
  }
}

try {
  await main()
  summary.status = 'passed'
} catch (error) {
  summary.status = 'failed'
  summary.error = error.stack || String(error)
  console.error(summary.error)
  process.exitCode = 1
} finally {
  summary.finishedAt = new Date().toISOString()
  save()
}
