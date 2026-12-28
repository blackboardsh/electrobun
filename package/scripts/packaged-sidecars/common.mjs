import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { copyFileSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { parseArgs } from 'node:util'
import { removeFixture as cleanup } from '../../src/hop/native/test-sidecars.mjs'
import { selectHutchBinary } from '../hutch-launcher.mjs'
import { macosZigTarget } from '../macos-release.js'
import { nativeSdkEnvironment, runNativeSdkCommand } from '../test-native-sdk-architecture.mjs'
import { verifyArchitectureDevkit } from '../verify-architecture-devkit.mjs'
import { parseHutchPragma, resolvePinnedHutchExecutable } from '../verify-release-toolchain.mjs'

export const pkg = resolve(import.meta.dirname, '../..')
export const source = join(pkg, 'src')
export const devkit = join(pkg, 'dist')
export const target = { platform: process.platform, arch: process.arch }
export const win = process.platform === 'win32'
export const mac = process.platform === 'darwin'
export const exe = win ? '.exe' : ''
export const reader = 'reader' + exe
export const json = file => JSON.parse(readFileSync(file, 'utf8'))
export const hash = file => createHash('sha256').update(readFileSync(file)).digest('hex')
export { cleanup }

export function excludeCottontail(env) {
  return env.ELECTROBUN_CI_EXCLUDE_COTTONTAIL === '1'
}

export function hasOdin(host = target) {
  return !(host.platform === 'win32' && host.arch === 'arm64')
}

export function parseOnly(args = process.argv.slice(2)) {
  const { values } = parseArgs({ args, options: { only: { type: 'string', multiple: true } } })
  if (!values.only) return
  assert.equal(values.only.length, 1, 'Use one --only with comma-separated names')
  return values.only[0]
}

export function selectRuntimes(supported, only, env) {
  const available = supported.filter(name => name !== 'cottontail' || !excludeCottontail(env))
  const selected = only === undefined ? available : only.split(',')
  assert.ok(selected.every(name => available.includes(name)) && new Set(selected).size === selected.length,
    'Expected distinct supported SDKs from ' + available.join(','))
  return { supported, selected, fullMatrixForTarget: selected.length === supported.length }
}

// Cottontail's Windows runtime uses narrow paths for startup resources.
// Keep its two executable directories ASCII and still exercise Unicode
// paths in the other parents and the custom binary's vendor directory.
export function projectPrefix(name, platform = process.platform) {
  const narrow = platform === 'win32' && (name === 'cottontail' || name === 'helpers')
  return (name === 'helpers' ? 'Helper matrix' : name) + (narrow ? ' ' : ' 雪 ')
}

export function writeConfig(cwd, version, identifier, build) {
  for (const file of ['icon.png', 'icon.ico']) copyFileSync(join(source, 'sdks/hop/starter', file), join(cwd, file))
  const config = {
    app: { name: 'Sidecar Probe', identifier, version: '0.0.1' },
    release: { generatePatch: false },
    build: { ...build, mac: { bundleMode: 'expanded', createDmg: false, codesign: true, notarize: false } },
  }
  writeFileSync(join(cwd, 'electrobun.config.ts'), 'export default ' + JSON.stringify(config))
  writeFileSync(join(cwd, 'hutch.config.ts'), 'export default ' + JSON.stringify({ electrobun: { version } }))
}

export function probe(command, args) {
  return execFileSync(command, args, { encoding: 'utf8', timeout: 60_000 }).trim()
}

export function requiredTools(role, selected) {
  const reader = role === 'parents' || selected.includes('binary')
  return { reader, zig: reader || selected.includes('zig'), go: selected.includes('go') }
}

function tools(summary, required) {
  // This validates the product against package/package.json as well as
  // the host architecture and all declared files in this kit.
  const { manifest, version } = verifyArchitectureDevkit(devkit, target)
  assert.equal(manifest.sidecarOwnerVersion, win ? undefined : 1)
  summary.version = version
  summary.manifestSha256 = hash(join(devkit, 'native-devkit.json'))
  const pins = parseHutchPragma(readFileSync(join(pkg, 'hutch.config.ts'), 'utf8'))
  if (process.env.EXPECTED_HUTCH_VERSION) assert.equal(process.env.EXPECTED_HUTCH_VERSION, pins.hutch)
  const hutch = resolvePinnedHutchExecutable(pins.hutch, (command, args) =>
    probe(command === 'hutch' ? selectHutchBinary() : command, args))
  summary.hutch = pins.hutch
  const zigName = process.env.ZIG || 'zig'
  const zig = /[\\/]/.test(zigName) ? resolve(zigName) : zigName
  if (required.zig) {
    summary.zig = probe(zig, ['version'])
    assert.equal(summary.zig, manifest.toolchains.zig.defaultVersion)
  }
  const env = nativeSdkEnvironment(process.env, devkit)
  env.HUTCH_BINARY = hutch
  env.HUTCH_ELECTROBUN_TARGET_ARCH = process.arch
  if (env.ZIG) env.ZIG = zig
  // nativeSdkEnvironment defaults to Bun only. Never override an explicit exclusion.
  if (summary.selected.includes('cottontail')) {
    assert.ok(!excludeCottontail(process.env), 'Cottontail is excluded from this run')
    delete env.ELECTROBUN_CI_EXCLUDE_COTTONTAIL
  }
  return { manifest, version, hutch, zig, env }
}

export async function runMatrix(role, details, exercise) {
  const diagnostics = mkdtempSync(join(process.env.RUNNER_TEMP || tmpdir(), 'packaged-' + role + '-'))
  console.log('Diagnostics', diagnostics)
  const summary = { target, status: 'running', startedAt: new Date().toISOString(), commands: [], ...details }
  const save = () => writeFileSync(join(diagnostics, 'summary.json'), JSON.stringify(summary, null, 2) + '\n')
  save()
  let root
  try {
    const required = requiredTools(role, summary.selected)
    const { manifest, version, hutch, zig, env } = tools(summary, required)
    async function run(command, args, cwd, label, timeoutMs) {
      const log = join(diagnostics, label + '.log')
      const result = await runNativeSdkCommand(command, args, { cwd, env, log, timeoutMs })
      const { signal, exitCode, durationMs, output } = result
      summary.commands.push({ label, signal, exitCode, durationMs })
      save()
      assert.equal(signal, null, label + ' terminated by signal, see ' + log)
      assert.equal(exitCode, 0, label + ' failed, see ' + log)
      assert.doesNotMatch(output, /\[waitForShutdownComplete\] Timed out/)
      return result
    }
    const temp = win && process.env.RUNNER_TEMP ? process.env.RUNNER_TEMP : tmpdir()
    root = mkdtempSync(join(temp, role === 'helpers' ? projectPrefix('helpers') : 'Native parents '))
    if (win && (role === 'helpers' || summary.selected.includes('cottontail'))) {
      assert.match(root, /^[\x00-\x7f]+$/, 'Choose an ASCII RUNNER_TEMP for Cottontail on Windows')
    }
    let goDirective
    if (required.go) {
      const go = readFileSync(join(devkit, manifest.layout.sdks.go.manifest), 'utf8')
      goDirective = go.match(/^[\t ]*go[\t ]+[\d.]+/m)[0].trim()
    }
    if (required.reader) {
      const args = ['build-exe', join(source, 'core/sidecar_fixture.zig'), '-lc', '-OReleaseSmall',
        ...(mac ? ['-target', macosZigTarget(process.arch)] : []), '-femit-bin=' + reader]
      const compile = await run(zig, args, root, 'reader', 300_000)
      summary.readerBuildMs = compile.durationMs
      const binary = join(root, reader)
      // Dev packaging preserves custom binaries. Unlike ARM Zig, Intel Zig
      // can emit an unsigned reader. Prepare the signed parent-suite input
      // once, before any host copies it. Leave the helper suite input as built.
      if (mac && role === 'parents') {
        if (process.arch === 'x64') probe('/usr/bin/codesign', ['--force', '--sign', '-', binary])
        probe('/usr/bin/codesign', ['--verify', '--strict', binary])
      }
      summary.readerSha256 = hash(binary)
    }
    save()
    await exercise({ root, manifest, version, goDirective, hutch, run, diagnostics, summary, save })
    summary.status = 'passed'
  } catch (error) {
    summary.status = 'failed'
    summary.error = error.stack || String(error)
    throw error
  } finally {
    summary.finishedAt = new Date().toISOString()
    try { save() } finally { if (root) await cleanup(root) }
  }
}
