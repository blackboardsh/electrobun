// Build the helper matrix once. The same Bun host exercises every adapter twice.
import assert from 'node:assert/strict'
import { randomUUID } from 'node:crypto'
import { copyFileSync, mkdirSync, readFileSync, readdirSync, statSync, writeFileSync } from 'node:fs'
import { basename, dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { verifyNativeBinaries } from '../verify-architecture-devkit.mjs'
import { bundlePaths } from '../../src/hop/native/test-sidecars.mjs'
import { exe as ext, hash, hasOdin, json, mac, parseOnly, pkg, probe, reader, runMatrix, selectRuntimes, target, writeConfig } from './common.mjs'

// Two different modules of each shareable runtime must resolve to the same
// executable. Cottontail uses its own directory with a capability-specific payload.
const allProbes = [
  { name: 'echo', runtime: 'spark', code: 0, echo: true, stderr: 'Spark echo 🐇' },
  { name: 'status', runtime: 'spark', code: 29 },
  { name: 'first', runtime: 'bun', code: 0, marker: 'first Bun helper\n' },
  { name: 'second', runtime: 'bun', code: 0, marker: 'second Bun helper\n' },
  { name: 'cotton', runtime: 'cottontail', code: 0, marker: 'Cottontail helper\n' },
  { name: 'zworker', runtime: 'zig', code: 0, marker: 'Zig helper' },
  { name: 'rworker', runtime: 'rust', code: 0, marker: 'Rust helper' },
  { name: 'gworker', runtime: 'go', code: 0, marker: 'Go helper' },
  { name: 'oworker', runtime: 'odin', code: 0, marker: 'Odin helper' },
  { name: 'custom', runtime: 'binary', code: 17, echo: true, stderr: 'Binary echo 名' },
]

export function selectHelpers(only, host = target, env = {}) {
  const supported = [...new Set(allProbes.map(p => p.runtime))].filter(name => name !== 'odin' || hasOdin(host))
  const selection = selectRuntimes(supported, only, env)
  // Always keep both shared-runtime probes together, in their original order.
  const probes = selection.selected.flatMap(runtime => allProbes.filter(p => p.runtime === runtime))
  return { ...selection, probes }
}

export function makeProject(root, version, goDirective, diagnostics, probes) {
  const sidecars = {}
  for (const { name, runtime, stderr, marker } of probes) {
    const relative = 'workers/' + (runtime === 'binary' ? 'Vendor 名' : name)
    const folder = join(root, relative)
    mkdirSync(folder, { recursive: true })
    const write = (path, text) => writeFileSync(join(folder, path), text + '\n')
    const entry = sidecars[name] = { root: relative }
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
      write('go.mod', 'module example.org/worker\n\n' + goDirective)
      write('main.go', 'package main\nimport "fmt"\nfunc main() { fmt.Print("Go helper") }')
    } else if (runtime === 'odin') {
      entry.odin = { entrypoint: 'main.odin' }
      write('main.odin', 'package main\nimport "core:fmt"\nmain :: proc() { fmt.print("Odin helper") }')
    } else assert.fail('Unknown helper runtime ' + runtime)
  }
  copyFileSync(join(import.meta.dirname, 'host.ts'), join(root, 'host.ts'))
  writeFileSync(join(root, 'cases.ts'), 'export const cases = ' + JSON.stringify(probes) + '\n')
  writeConfig(root, version, 'org.electrobun.helpers.' + randomUUID(), {
    mainProcess: 'bun', bun: { entrypoint: 'host.ts' }, sidecars,
  })
  writeFileSync(join(diagnostics, 'cases.json'), JSON.stringify(probes, null, 2))
}

export function verifyHelpers(root, paths, kitManifest, diagnostics, probes) {
  const metadata = join(paths.sidecars, 'sidecars.json')
  copyFileSync(metadata, join(diagnostics, 'sidecars.json'))
  const { schemaVersion, target: packagedTarget, sidecars } = json(metadata)
  assert.equal(schemaVersion, 1)
  assert.equal(packagedTarget, kitManifest.target.os + '-' + kitManifest.target.arch)
  assert.deepEqual(Object.keys(sidecars).sort(), probes.map(p => p.name).sort())

  const expected = new Set()
  function checkFile(relative) {
    const info = statSync(join(paths.sidecars, relative))
    assert.ok(info.isFile() && info.size > 0, 'Expected a nonempty file at ' + relative)
  }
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
      checkFile(entry.entrypoint)
    } else assert.equal(entry.entrypoint, undefined)
  }
  for (const [a, b] of [['first', 'second'], ['echo', 'status']]) {
    if (!sidecars[a] && !sidecars[b]) continue
    assert.equal(sidecars[a].executable, sidecars[b].executable)
    assert.notEqual(hash(join(paths.sidecars, sidecars[a].entrypoint)), hash(join(paths.sidecars, sidecars[b].entrypoint)))
  }

  const runtimes = []
  if (sidecars.first) runtimes.push('bun' + ext)
  if (sidecars.echo) runtimes.push('spark' + ext)
  if (sidecars.cotton) {
    runtimes.push('cottontail-cotton')
    checkFile('_runtimes/cottontail-cotton/cottontail-core/host-bootstrap.jsc')
  }
  const contents = [...Object.keys(sidecars), 'sidecars.json']
  if (runtimes.length) {
    contents.push('_runtimes')
    assert.deepEqual(readdirSync(join(paths.sidecars, '_runtimes')).sort(), runtimes.sort())
  }
  assert.deepEqual(readdirSync(paths.sidecars).sort(), contents.sort())
  if (sidecars.custom) {
    assert.equal(readFileSync(join(paths.sidecars, 'custom/description.txt'), 'utf8'), 'Bundled helper companion\n')
    assert.equal(hash(join(paths.sidecars, sidecars.custom.executable)), hash(join(root, reader)),
      'Dev package changed the custom binary')
  }
  return { expected, sidecars }
}

function verifyPackage(root, kitManifest, diagnostics, summary, probes) {
  const paths = bundlePaths(root, kitManifest.target)
  const built = json(join(paths.resources, 'build.json'))
  assert.equal(built.mainProcess, 'bun')
  assert.equal(built.electrobunVersion, kitManifest.product.version)
  assert.equal(built.sidecarOwnerVersion, kitManifest.sidecarOwnerVersion)
  const { expected, sidecars } = verifyHelpers(root, paths, kitManifest, diagnostics, probes)
  summary.sidecars = {
    helpers: probes.length, adapters: Array.from(new Set(probes.map(p => p.runtime))),
    binaries: verifyNativeBinaries(paths.sidecars, { ...target, requiredPaths: [...expected] }).count,
    runtimeBytes: Object.fromEntries(['first', 'echo', 'cotton'].filter(name => sidecars[name]).map(name => {
      const entry = sidecars[name]
      return [entry.runtime, statSync(join(paths.sidecars, entry.executable)).size]
    })),
  }
  summary.appBinaries = verifyNativeBinaries(paths.bin, { ...target,
    requiredPaths: [basename(paths.launcher), basename(paths.supervisor)] }).count
  if (mac && sidecars.echo) {
    // This is a dev Bun host. Only Spark seals the outer dev bundle.
    probe('codesign', ['--verify', '--strict', join(paths.sidecars, sidecars.echo.executable)])
  }
  return paths.launcher
}

export function verifyResults(output, phase, summary, probes = selectHelpers().probes) {
  const rows = Array.from(output.matchAll(/HELPER_OK (\{[^\r\n]*\})/g), match => JSON.parse(match[1]))
  summary.phases.push({ phase, rows })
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

async function exercise({ root, manifest, version, goDirective, hutch, run, diagnostics, summary, save }, probes) {
  makeProject(root, version, goDirective, diagnostics, probes)
  const { output: build } = await run(hutch, ['electrobun', 'build', '--env=dev'], root, 'build', 40 * 60_000)
  summary.incrementalBuildBytes = Object.fromEntries(Array.from(build.matchAll(
    /sidecar ([a-z]+): (\d+) bytes/g), match => [match[1], Number(match[2])]))
  const launcher = verifyPackage(root, manifest, diagnostics, summary, probes)
  save()
  for (const phase of ['launch', 'restart']) {
    const { output } = await run(launcher, [], dirname(launcher), phase, 180_000)
    verifyResults(output, phase, summary, probes)
    save()
  }
  console.log('Selected helper matrix passed twice', summary.sidecars)
}

if (import.meta.main ?? (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url))) {
  const { probes, ...selection } = selectHelpers(parseOnly(), target, process.env)
  await runMatrix('helpers', { phases: [], ...selection }, context => exercise(context, probes))
}
