// Diagnostic checkout only. Run with a paired beta.60 native devkit in package/dist.
import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { createHash, randomUUID } from 'node:crypto'
import { cpSync, copyFileSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { basename, dirname, join, resolve } from 'node:path'
import { selectHutchBinary } from '../hutch-launcher.mjs'
import { macosZigTarget } from '../macos-release.js'
import { nativeSdkEnvironment, runNativeSdkCommand } from '../test-native-sdk-architecture.mjs'
import { verifyArchitectureDevkit, verifyNativeBinaries } from '../verify-architecture-devkit.mjs'
import { bundlePaths } from '../../src/hop/native/test-sidecars.mjs'

const pkg = resolve(import.meta.dirname, '../..')
const kit = join(pkg, 'dist')
const target = { platform: process.platform, arch: process.arch }
const mac = process.platform === 'darwin'
const win = process.platform === 'win32'
const ext = win ? '.exe' : ''
const reader = 'reader' + ext
const odin = !(win && process.arch === 'arm64')
const diagnostics = mkdtempSync(join(process.env.RUNNER_TEMP || tmpdir(), 'packaged-helpers-'))
const summary = { target, status: 'running', startedAt: new Date().toISOString(), commands: [], phases: [] }
const save = () => writeFileSync(join(diagnostics, 'summary.json'), JSON.stringify(summary, null, 2) + '\n')
const json = file => JSON.parse(readFileSync(file, 'utf8'))
const hash = file => createHash('sha256').update(readFileSync(file)).digest('hex')
console.log('Evidence', diagnostics)
save()

// Two different modules of each shareable runtime must resolve to the same
// executable. Cottontail uses its own directory with a capability-specific payload.
const probes = [
  { name: 'echo', runtime: 'spark', code: 0, echo: true, stderr: 'Spark echo 🐇' },
  { name: 'status', runtime: 'spark', code: 29 },
  { name: 'first', runtime: 'bun', code: 0, marker: 'first Bun helper\n' },
  { name: 'second', runtime: 'bun', code: 0, marker: 'second Bun helper\n' },
  { name: 'cotton', runtime: 'cottontail', code: 0, marker: 'Cottontail helper\n' },
  { name: 'zworker', runtime: 'zig', code: 0, marker: 'Zig helper' },
  { name: 'rworker', runtime: 'rust', code: 0, marker: 'Rust helper' },
  { name: 'gworker', runtime: 'go', code: 0, marker: 'Go helper' },
  ...(odin ? [{ name: 'oworker', runtime: 'odin', code: 0, marker: 'Odin helper' }] : []),
  { name: 'custom', runtime: 'binary', code: 17, echo: true, stderr: 'Binary echo 名' },
].filter(c => c.name === 'cotton')

function probe(command, args) {
  return execFileSync(command, args, { encoding: 'utf8', timeout: 60_000 }).trim()
}

async function run(command, args, cwd, env, label, timeoutMs) {
  const log = join(diagnostics, label + '.log')
  const result = await runNativeSdkCommand(command, args, { cwd, env, log, timeoutMs })
  const { signal, exitCode, durationMs, output } = result
  summary.commands.push({ label, signal, exitCode, durationMs })
  save()
  assert.equal(signal, null, label + ' terminated by signal, see ' + log)
  assert.equal(exitCode, 0, label + ' failed, see ' + log)
  assert.doesNotMatch(output, /\[waitForShutdownComplete\] Timed out/)
  return output
}

function makeProject(root, version) {
  const sidecars = {}
  for (const { name, runtime, stderr, marker } of probes) {
    const relative = 'workers/' + (runtime === 'binary' ? 'Vendor 名' : name)
    const folder = join(root, relative)
    mkdirSync(folder, { recursive: true })
    const write = (path, text) => writeFileSync(join(folder, path), text + '\n')
    const entry = sidecars[name] = { root: relative }
    if (runtime === "cottontail") entry.launch = {env:["SYSTEMROOT","WINDIR","TEMP","TMP","USERPROFILE","APPDATA","LOCALAPPDATA","COMSPEC","PATH"]}
    if (stderr) entry.launch = { allowArgs: true }
    if (runtime === 'binary') {
      copyFileSync(join(root, reader), join(folder, reader))
      entry.binary = reader
      entry.files = ['description.txt']
      write('description.txt', 'Bundled helper companion')
      continue
    }
    entry.mainProcess = runtime
    if (runtime === 'spark') {
      entry.spark = { entrypoint: 'main.ts', optimize: 'releaseSmall' }
      if (name === 'echo') copyFileSync(join(pkg, 'src/hop/native/fixture/sidecar/echo.ts'), join(folder, 'main.ts'))
      else write('main.ts', 'export function run(): i32 { return 29 }')
    } else if (runtime === 'bun' || runtime === 'cottontail') {
      entry[runtime] = { entrypoint: 'main.ts' }
      write('main.ts', 'console.log(' + JSON.stringify(marker.trimEnd()) + ')')
    } else if (runtime === 'zig') {
      write('build.zig', `const std = @import("std");
pub fn build(b: *std.Build) void {
    const exe = b.addExecutable(.{
        .name = "main",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = b.standardTargetOptions(.{}),
            .optimize = b.standardOptimizeOption(.{}),
            .link_libc = true,
        }),
    });
    b.installArtifact(exe);
}`)
      write('main.zig', `const std = @import("std");
pub fn main(init: std.process.Init) !void {
    try std.Io.File.stdout().writeStreamingAll(init.io, "Zig helper");
}`)
    } else if (runtime === 'rust') {
      entry.rust = { manifest: 'Cargo.toml', binary: 'hello' }
      write('Cargo.toml', '[package]\nname="hello"\nversion="0.0.1"\nedition="2021"\n[[bin]]\nname="hello"\npath="main.rs"')
      // Hutch invokes cargo build --locked even for a standalone helper.
      write('Cargo.lock', 'version = 4\n\n[[package]]\nname = "hello"\nversion = "0.0.1"')
      write('main.rs', 'fn main() { print!("Rust helper"); }')
    } else if (runtime === 'go') {
      entry.go = { package: '.' }
      write('go.mod', 'module example.org/worker\n\ngo 1.26.0')
      write('main.go', 'package main\nimport "fmt"\nfunc main() { fmt.Print("Go helper") }')
    } else if (runtime === 'odin') {
      entry.odin = { entrypoint: 'main.odin' }
      write('main.odin', 'package main\nimport "core:fmt"\nmain :: proc() { fmt.print("Odin helper") }')
    } else assert.fail('Unknown helper runtime ' + runtime)
  }
  copyFileSync(join(import.meta.dirname, 'host.ts'), join(root, 'host.ts'))
  writeFileSync(join(root, 'cases.ts'), 'export const cases = ' + JSON.stringify(probes) + '\n')
  for (const icon of ['icon.ico', 'icon.png']) copyFileSync(join(pkg, 'src/sdks/hop/starter', icon), join(root, icon))
  const config = {
    app: { name: 'Sidecar Probe', identifier: 'org.electrobun.helpers.' + randomUUID(), version: '0.0.1' },
    release: { generatePatch: false },
    build: {
      mainProcess: 'bun', bun: { entrypoint: 'host.ts' }, sidecars,
      mac: { bundleMode: 'expanded', createDmg: false, codesign: true, notarize: false },
    },
  }
  writeFileSync(join(root, 'hutch.config.ts'), 'export default ' + JSON.stringify({ electrobun: { version } }))
  writeFileSync(join(root, 'electrobun.config.ts'), 'export default ' + JSON.stringify(config))
  writeFileSync(join(diagnostics, 'cases.json'), JSON.stringify(probes, null, 2))
}

function verifyPackage(root, kitManifest) {
  const paths = bundlePaths(root, kitManifest.target)
  const built = json(join(paths.resources, 'build.json'))
  assert.equal(built.mainProcess, 'bun')
  assert.equal(built.electrobunVersion, kitManifest.product.version)
  assert.equal(built.sidecarOwnerVersion, kitManifest.sidecarOwnerVersion)
  const metadata = join(paths.sidecars, 'sidecars.json')
  copyFileSync(metadata, join(diagnostics, 'sidecars.json'))
  const { schemaVersion, target: packagedTarget, sidecars } = json(metadata)
  assert.equal(schemaVersion, 1)
  assert.equal(packagedTarget, kitManifest.target.os + '-' + kitManifest.target.arch)
  assert.deepEqual(Object.keys(sidecars).sort(), probes.map(p => p.name).sort())

  const expected = new Set()
  for (const { name, runtime, stderr } of probes) {
    const entry = sidecars[name]
    const guest = ['bun', 'spark', 'cottontail'].includes(runtime)
    assert.equal(entry.runtime, runtime)
    assert.deepEqual(entry.launch, { allowArgs: Boolean(stderr), env: [] })
    const directory = runtime === 'cottontail' ? '_runtimes/cottontail-' + name : '_runtimes'
    const file = guest ? directory + '/' + runtime + ext
      : name + '/' + (runtime === 'binary' ? reader : name + ext)
    assert.equal(entry.executable, file)
    expected.add(file)
    if (guest) {
      assert.equal(entry.entrypoint, name + (runtime === 'spark' ? '/main.wasm' : '/index.js'))
      assert.ok(statSync(join(paths.sidecars, entry.entrypoint)).size > 0)
    } else assert.equal(entry.entrypoint, undefined)
  }
  for (const [a, b] of [['first', 'second'], ['echo', 'status']]) {
    assert.equal(sidecars[a].executable, sidecars[b].executable)
    assert.notEqual(hash(join(paths.sidecars, sidecars[a].entrypoint)), hash(join(paths.sidecars, sidecars[b].entrypoint)))
  }

  assert.deepEqual(readdirSync(join(paths.sidecars, '_runtimes')).sort(), ['bun' + ext, 'cottontail-cotton', 'spark' + ext])
  assert.equal(readFileSync(join(paths.sidecars, 'custom/description.txt'), 'utf8'), 'Bundled helper companion\n')
  if (!mac) assert.equal(hash(join(paths.sidecars, sidecars.custom.executable)), hash(join(root, reader)))
  summary.sidecars = {
    helpers: probes.length, adapters: Array.from(new Set(probes.map(p => p.runtime))),
    binaries: verifyNativeBinaries(paths.sidecars, { ...target, requiredPaths: [...expected] }).count,
    runtimeBytes: Object.fromEntries(['first','echo','cotton'].map(name => {
      const entry = sidecars[name]
      return [entry.runtime, statSync(join(paths.sidecars, entry.executable)).size]
    })),
  }
  summary.appBinaries = verifyNativeBinaries(paths.bin, { ...target,
    requiredPaths: [basename(paths.launcher), basename(paths.supervisor)] }).count
  if (mac) {
    // This is a dev Bun host. Only Spark seals the outer dev bundle.
    probe('codesign', ['--verify', '--strict', join(paths.sidecars, sidecars.echo.executable)])
  }
  return paths.launcher
}

function verifyResults(output, phase) {
  const rows = Array.from(output.matchAll(/HELPER_OK (\{[^\r\n]*\})/g), match => JSON.parse(match[1]))
  summary.phases.push({ phase, rows })
  save()
  assert.equal(rows.length, probes.length)
  assert.doesNotMatch(output, /HELPER_FAILED/)
  for (const [index, { name, echo, marker, stderr, code }] of probes.entries()) {
    const expected = {
      name, code, stdin: echo ? 65557 : 0,
      stdout: echo ? 65557 : Buffer.byteLength(marker || ''), stderr: Buffer.byteLength(stderr || ''),
      retired: true,
    }
    assert.deepEqual(rows[index], expected)
  }
  const markers = Array.from(output.matchAll(/PASS packaged-helper matrix (\d+)/g), match => Number(match[1]))
  assert.deepEqual(markers, [probes.length])
}

async function main() {
  const { manifest, version } = verifyArchitectureDevkit(kit, target)
  assert.equal(version, '2.0.9-beta.59')
  assert.equal(manifest.sidecarOwnerVersion, undefined)
  summary.version = version
  summary.manifestSha256 = hash(join(kit, 'native-devkit.json'))
  const pin = process.env.EXPECTED_HUTCH_VERSION || '0.32.0-canary.10'
  const hutch = probe(selectHutchBinary(), ['self', 'path', pin])
  summary.hutch = probe(hutch, ['--version'])
  assert.equal(summary.hutch, pin)
  const zig = process.env.ZIG && /[\\/]/.test(process.env.ZIG) ? resolve(process.env.ZIG) : process.env.ZIG || 'zig'
  summary.zig = probe(zig, ['version'])
  assert.equal(summary.zig, manifest.toolchains.zig.defaultVersion)
  const env = nativeSdkEnvironment(process.env, kit)
  env.HUTCH_BINARY = hutch
  env.HUTCH_ELECTROBUN_TARGET_ARCH = process.arch
  if (env.ZIG) env.ZIG = zig
  delete env.ELECTROBUN_CI_EXCLUDE_COTTONTAIL
  const root = mkdtempSync(join(tmpdir(), 'Helper matrix control '))
  try {
    makeProject(root, version)
    const build = await run(hutch, ['electrobun', 'build', '--env=dev'], root, env, 'build', 40 * 60_000)
    summary.incrementalBuildBytes = Object.fromEntries(Array.from(build.matchAll(
      /sidecar ([a-z]+): (\d+) bytes/g), match => [match[1], Number(match[2])]))
    const results=[]
    for (const name of ['plain', '雪', 'plain2']) {
      const work=join(root, name+' run')
      mkdirSync(work)
      const paths=bundlePaths(work,manifest.target)
      cpSync(join(root,'build'),join(work,'build'),{recursive:true})
      const {executable,entrypoint}=json(join(paths.sidecars, 'sidecars.json')).sidecars.cotton
      const guest=join(paths.sidecars,entrypoint), tool=join(paths.sidecars,executable)
      const direct=spawnSync(tool,[guest],{cwd:dirname(guest),env:{},timeout:30000,encoding:'utf8'})
      const system=spawnSync(tool,[guest],{cwd:dirname(guest),env:process.env,timeout:30000,encoding:'utf8'})
      const parent=spawnSync(paths.launcher,[],{cwd:dirname(paths.launcher),env,timeout:45000,encoding:'utf8'})
      function info(o) { return [o.status, o.signal,o.error?.message,(o.stdout||'').trim().slice(-200),(o.stderr||'').trim().slice(-400)] }
      const test={name,hash:hash(tool),direct:info(direct),system:info(system),viaBun:info(parent)}
      test.reports=[...(parent.stdout||'').split(/\r?\n/),...(parent.stderr||'').split(/\r?\n/)].filter(s=>s.includes("CONTROL_RESULT "))
      for (const report of test.reports) console.log(name,report)
      results.push(test)
      console.log("CONTROL",JSON.stringify(test))
    }
    summary.controls=results
    save()
    assert.equal(new Set(results.map(t=>t.hash)).size,1)
    for(const row of results) {
      for(const key of ['system','direct']){ assert.equal(row[key][0],0);assert.equal(row[key][3],'Cottontail helper') }
      assert.equal(row.viaBun[0],0)
    }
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

