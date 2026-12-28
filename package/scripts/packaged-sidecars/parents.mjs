// Run one build and two launches for each supported SDK. For a subset,
// pass --only zig,rust,go,odin,bun,cottontail,sparkSmall,sparkFast.
import assert from 'node:assert/strict'
import { createHash, randomUUID } from 'node:crypto'
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { basename, dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { parseArgs } from 'node:util'
import { verifyNativeSdkReleaseCore } from '../test-native-sdk-architecture.mjs'
import { verifyNativeBinaries } from '../verify-architecture-devkit.mjs'
import { bundlePaths, verifyBundle } from '../../src/hop/native/test-sidecars.mjs'
import {
  cleanup, devkit, excludeCottontail, exe, hash, hasOdin, json, mac, pkg, probe, projectPrefix, reader,
  runMatrix, source, target, win, writeConfig,
} from './common.mjs'

const fixtures = import.meta.dirname
const native = new Set(['zig', 'rust', 'go', 'odin'])
const modes = { sparkSmall: 'releaseSmall', sparkFast: 'releaseFast' }

export function selectParents(only, host = target, env = {}) {
  const supported = [...native].filter(sdk => sdk !== 'odin' || hasOdin(host))
  supported.push('bun', 'cottontail', ...Object.keys(modes))
  const available = supported.filter(name => name !== 'cottontail' || !excludeCottontail(env))
  const selected = only === undefined ? available : only.split(',')
  assert.ok(selected.every(name => available.includes(name)) && new Set(selected).size === selected.length,
    'Expected distinct supported SDKs from ' + available.join(','))
  return { supported, selected, fullMatrixForTarget: selected.length === supported.length, cases: [] }
}

function writeProject(root, sdk, version, identifier, goDirective) {
  const cwd = mkdtempSync(join(root, projectPrefix(sdk)))
  const vendor = 'Vendor 名'
  mkdirSync(join(cwd, vendor))
  copyFileSync(join(root, reader), join(cwd, vendor, reader))
  const build = {
    mainProcess: sdk,
    sidecars: { reader: { root: vendor, binary: reader, launch: { allowArgs: true, env: ['READER_MODE'] } } },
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
      'module parent.electrobun.dev\n\n' + goDirective + '\n\nrequire electrobun v0.0.0\n\nreplace electrobun => ./.hutch/devkit/go-sdk\n')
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
  writeConfig(cwd, version, identifier, build)
  return cwd
}

function checkBundle(cwd, sdk, manifest, result, summary) {
  const paths = bundlePaths(cwd, manifest.target)
  verifyBundle(paths, manifest.target, undefined, manifest.sidecarOwnerVersion)
  const meta = json(join(paths.resources, 'build.json'))
  assert.equal(meta.electrobunVersion, manifest.product.version)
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

async function exercise({ root, manifest, version, goDirective, hutch, run, summary, save }) {
  const parents = summary.selected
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
      cwd = writeProject(root, sdk, version, identifier, goDirective)
      const build = await run(hutch, ['electrobun', 'build', '--env=dev'], cwd, sdk + '-build', 25 * 60_000)
      result.buildMs = build.durationMs
      const launcher = checkBundle(cwd, sdk, manifest, result, summary)
      const marker = sdk === 'odin' ? 'Odin sidecar smoke passed' : native.has(sdk)
        ? 'PASS packaged-parent ' + sdk : modes[sdk] ? 'pass' : 'PASS sidecar echo and cancellation (262151 bytes)'
      for (const phase of ['launch', 'restart']) {
        const runResult = await run(launcher, [], dirname(launcher), sdk + '-' + phase, 60_000)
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
      if (storage) cleanup(storage)
      if (cwd) cleanup(cwd)
    }
  }
  const failed = summary.cases.filter(c => c.status !== 'passed').map(c => c.sdk)
  assert.deepEqual(failed, [], 'Packaged parent failures: ' + failed.join(', '))
  assert.equal(summary.cases.length, parents.length)
  console.log('All selected parents passed both launches', parents)
}

if (import.meta.main ?? (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url))) {
  const { values } = parseArgs({ options: { only: { type: 'string' } } })
  await runMatrix('parents', selectParents(values.only, target, process.env), exercise)
}
