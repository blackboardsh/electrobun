// Build and launch real desktop bundles with the supplied Hutch and devkit.
// See fixture/sidecar/README.md for host prerequisites and separate Cottontail runs.
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { createHash, randomUUID } from 'node:crypto'
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs'
import { rm } from 'node:fs/promises'
import { homedir, tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { parseArgs } from 'node:util'
import { runNativeSdkCommand } from '../../../scripts/test-native-sdk-architecture.mjs'

const fixture = join(import.meta.dirname, 'fixture/sidecar')
const sdk = join(import.meta.dirname, '../../sdks')
const rpc = join(sdk, 'main/__tests__')
const json = path => JSON.parse(readFileSync(path, 'utf8'))
const host = { darwin: 'macos', win32: 'win', linux: 'linux' }[process.platform]
const suffix = host === 'win' ? '.exe' : ''

// On Node 24.12 for Windows ARM64, rmSync can silently leave Unicode
// paths in place. Await removal before the next launch or fixture.
export function removeFixture(path) {
  return rm(path, { recursive: true, force: true, maxRetries: 6, retryDelay: 250 })
}

export function bundlePaths(root, { os, arch }) {
  const mac = os === 'macos'
  const win = os === 'win'
  const ext = mac ? '.dylib' : win ? '.dll' : '.so'
  const exe = win ? '.exe' : ''
  const app = join(root, 'build', 'dev-' + os + '-' + arch, mac ? 'Sidecar Probe-dev.app' : 'SidecarProbe-dev')
  const contents = mac ? join(app, 'Contents') : app
  const bin = join(contents, mac ? 'MacOS' : 'bin')
  const resources = join(contents, 'Resources')
  return {
    app, bin, resources, exe,
    launcher: join(bin, 'launcher' + exe),
    supervisor: join(bin, (win ? '' : 'lib') + 'ElectrobunSidecars' + ext),
    guest: join(bin, 'spark-guest' + ext),
    sidecars: join(resources, 'sidecars'),
  }
}

export function verifyBundle(paths, target, optimize, ownerVersion) {
  const { resources, supervisor, guest, launcher, sidecars, exe } = paths
  for (const file of [launcher, supervisor]) assert.ok(existsSync(file), 'Missing ' + file)
  const metadata = json(join(resources, 'build.json'))
  assert.equal(metadata.sidecarOwnerVersion, ownerVersion, 'Packaged supervisor protocol differs from devkit')
  const manifest = json(join(sidecars, 'sidecars.json'))
  assert.equal(manifest.schemaVersion, 1)
  assert.equal(manifest.target, target.os + '-' + target.arch)
  const expected = optimize ? {
    echo: ['spark', '_runtimes/spark' + exe, 'echo/main.wasm'],
    linger: ['bun', '_runtimes/bun' + exe, 'linger/index.js'],
    witness: ['binary', 'witness/witness' + exe],
  } : { reader: ['binary', 'reader/reader' + exe] }
  assert.deepEqual(Object.keys(manifest.sidecars).sort(), Object.keys(expected).sort())
  for (const [name, [runtime, executable, entrypoint]] of Object.entries(expected)) {
    const helper = manifest.sidecars[name]
    assert.equal(helper.runtime, runtime)
    assert.equal(helper.executable, executable)
    assert.equal(helper.entrypoint, entrypoint)
    assert.ok(existsSync(join(sidecars, executable)), 'Missing ' + executable)
    if (entrypoint) assert.ok(existsSync(join(sidecars, entrypoint)), 'Missing ' + entrypoint)
  }
  // A successful launch alone can't detect a silent fallback to the interpreter.
  if (optimize) {
    assert.equal(existsSync(join(resources, 'main.wasm')), optimize === 'releaseSmall')
    assert.equal(existsSync(guest), optimize === 'releaseFast')
  }
}

function storagePath(identifier) {
  const key = createHash('sha256').update(identifier + '\0dev').digest('hex')
  const base = host === 'win' ? process.env.LOCALAPPDATA
    : host === 'macos' ? join(homedir(), 'Library', 'Application Support')
    : process.env.XDG_DATA_HOME || join(homedir(), '.local', 'share')
  return join(base, 'Electrobun', 'Spark', key)
}

function compileWitness(cwd) {
  const source = join(fixture, 'witness.c')
  if (host === 'win') {
    execFileSync('cl.exe', ['/nologo', '/O1', source, '/Fe:witness.exe'], { cwd, stdio: 'inherit' })
  } else {
    const [compiler, ...args] = host === 'macos' ? ['xcrun', 'clang'] : [process.env.CC || 'cc']
    execFileSync(compiler, [...args, source, '-o', 'witness'], { cwd, stdio: 'inherit' })
  }
}

function sparkProject(cwd, root, optimize) {
  writeFileSync(join(cwd, 'view.html'), '<body></body>')
  writeFileSync(join(cwd, 'style.css'), '')
  mkdirSync(join(cwd, 'workers'))
  mkdirSync(join(cwd, 'Vendor 名'))
  copyFileSync(join(fixture, 'main.ts'), join(cwd, 'main.ts'))
  for (const file of ['echo.ts', 'linger.ts']) copyFileSync(join(fixture, file), join(cwd, 'workers', file))
  copyFileSync(join(root, 'witness' + suffix), join(cwd, 'Vendor 名', 'witness' + suffix))
  return {
    mainProcess: 'spark',
    spark: { entrypoint: 'main.ts', optimize },
    sidecars: {
      echo: { root: 'workers', mainProcess: 'spark', spark: { entrypoint: 'echo.ts' }, launch: { allowArgs: true } },
      linger: { root: 'workers', mainProcess: 'bun', bun: { entrypoint: 'linger.ts' } },
      witness: { root: 'Vendor 名', binary: 'witness' + suffix },
    },
  }
}

function rpcProject(cwd, devkit, runtime) {
  const reader = 'reader' + suffix
  // Compile against the actual packaged SDK. Keep the test app's relative
  // import unchanged and project it through Hutch's public SDK alias.
  execFileSync(process.env.ZIG || 'zig', ['build-exe', '-OReleaseSmall', '--dep', 'rpc',
    '-Mroot=' + join(rpc, 'sidecar-rpc-echo.zig'), '-Mrpc=' + join(devkit, 'zig-sdk/sidecar_rpc.zig'),
    '-femit-bin=' + reader], { cwd, stdio: 'inherit', timeout: 180000 })
  mkdirSync(join(cwd, 'tests'))
  copyFileSync(join(rpc, 'sidecar-rpc.app.ts'), join(cwd, 'tests/main.ts'))
  writeFileSync(join(cwd, 'index.ts'), 'export * from "electrobun/main"\n')
  return {
    mainProcess: runtime, [runtime]: { entrypoint: 'tests/main.ts' },
    sidecars: { reader: { binary: reader } },
  }
}

async function checkCommand(cwd, command, args, timeoutMs, env = process.env) {
  const result = await runNativeSdkCommand(command, args, { cwd, env, timeoutMs, log: join(cwd, 'sidecar.log') })
  assert.equal(result.signal, null)
  assert.equal(result.exitCode, 0, command + ' failed')
  assert.doesNotMatch(result.output, /\[waitForShutdownComplete\] Timed out/)
  return result.output
}

function verifySparkResults(storage, optimize) {
  const failure = join(storage, 'failure')
  if (existsSync(failure)) throw Error(optimize + ' failed ' + readFileSync(failure, 'utf8'))
  assert.equal(readFileSync(join(storage, 'result'), 'utf8'), 'pass')
  for (const [name, reason] of [['cancelled', 'Bun helper survived cancellation'], ['pid', 'witness survived approved quit']]) {
    const pid = Number(readFileSync(join(storage, name), 'utf8'))
    assert(Number.isSafeInteger(pid) && pid > 1)
    assert.throws(() => process.kill(pid, 0), { code: 'ESRCH' }, reason)
  }
  console.log(optimize, 'passed Spark queue, handles, denial, Bun cancellation, veto and teardown')
}

async function buildAndRun(root, devkit, hutch, runtime, optimize) {
  const { product, target, sidecarOwnerVersion } = json(join(devkit, 'native-devkit.json'))
  const cwd = mkdtempSync(join(root, 'app '))
  const identifier = 'org.electrobun.sidecars.' + randomUUID()
  const storage = storagePath(identifier)
  assert(!existsSync(storage))
  try {
    const build = optimize ? sparkProject(cwd, root, optimize) : rpcProject(cwd, devkit, runtime)
    const config = {
      app: { name: 'Sidecar Probe', identifier, version: '0.0.1' },
      release: { generatePatch: false },
      build: { ...build, mac: { bundleMode: 'expanded', createDmg: false, codesign: true, notarize: false } },
    }
    writeFileSync(join(cwd, 'electrobun.config.ts'), 'export default ' + JSON.stringify(config))
    writeFileSync(join(cwd, 'hutch.config.ts'), 'export default ' + JSON.stringify({ electrobun: { version: product.version } }))
    for (const icon of ['icon.png', 'icon.ico']) copyFileSync(join(sdk, 'hop/starter', icon), join(cwd, icon))
    await checkCommand(cwd, hutch, ['electrobun', 'build', '--env=dev'], 240000,
      { ...process.env, HUTCH_ELECTROBUN_DEVKIT_ROOT: devkit })
    const paths = bundlePaths(cwd, target)
    verifyBundle(paths, target, optimize, sidecarOwnerVersion)
    if (host === 'macos' && optimize) {
      execFileSync('codesign', ['--verify', '--strict', '--deep', paths.app], { stdio: 'inherit' })
      // The app seal treats this helper as data. Verify the actual executable
      // from the manifest too, including on Intel where unsigned code can run.
      execFileSync('codesign', ['--verify', '--strict', join(paths.sidecars, '_runtimes/spark')], { stdio: 'inherit' })
    }
    const output = await checkCommand(cwd, paths.launcher, [], optimize ? 30000 : 60000)
    if (optimize) verifySparkResults(storage, optimize)
    else assert.match(output, /PASS framed sidecar binary, RPC, stderr, cancellation and recovery/)
  } finally {
    try { await removeFixture(storage) } finally { await removeFixture(cwd) }
  }
}

if (import.meta.main) {
  const { values, positionals } = parseArgs({ allowPositionals: true,
    options: { cottontail: { type: 'boolean' }, pinned: { type: 'boolean' } } })
  if (!positionals[0] || positionals.length > 2)
    throw Error('Usage: node test-sidecars.mjs <native devkit> [hutch executable] [--cottontail]')
  const devkit = resolve(positionals[0])
  let hutch = positionals[1] ? resolve(positionals[1]) : 'hutch'
  if (values.pinned) {
    const version = process.env.EXPECTED_HUTCH_VERSION
    assert.ok(version, 'Missing EXPECTED_HUTCH_VERSION')
    hutch = execFileSync(hutch, ['self', 'path', version], { encoding: 'utf8' }).trim()
    assert.equal(execFileSync(hutch, ['--version'], { encoding: 'utf8' }).trim(), version)
  }
  const { product, target } = json(join(devkit, 'native-devkit.json'))
  assert.equal(product.name, 'electrobun')
  assert.equal(target.os, host, 'Expected a native devkit')
  assert.equal(target.arch, process.arch, 'Run with the native Node architecture')
  const root = mkdtempSync(join(tmpdir(), 'Spark sidecars 雪 '))
  try {
    if (!values.cottontail) {
      compileWitness(root)
      for (const optimize of ['releaseSmall', 'releaseFast']) await buildAndRun(root, devkit, hutch, 'spark', optimize)
    }
    await buildAndRun(root, devkit, hutch, values.cottontail ? 'cottontail' : 'bun')
  } finally {
    await removeFixture(root)
  }
}
