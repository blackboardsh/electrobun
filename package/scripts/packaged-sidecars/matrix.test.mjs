import assert from 'node:assert/strict'
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import test from 'node:test'
import { cleanup, exe, hasOdin, json, parseOnly, projectPrefix, reader, requiredTools } from './common.mjs'
import { selectParents } from './parents.mjs'
import { makeProject, selectHelpers, verifyHelpers, verifyResults } from './helpers.mjs'

test('only Windows ARM64 omits Odin, with both Spark modes selectable as distinct cases', () => {
  for (const platform of ['linux', 'darwin', 'win32']) {
    for (const arch of ['x64', 'arm64']) {
      const host = { platform, arch }
      const odin = platform !== 'win32' || arch !== 'arm64'
      const all = selectParents(undefined, host)
      assert.equal(all.fullMatrixForTarget, true)
      assert.equal(all.selected.length, odin ? 8 : 7)
      assert.equal(all.selected.includes('odin'), odin)
      if (!odin) assert.throws(() => selectParents('odin', host))
      const subset = selectParents('sparkFast,sparkSmall', host)
      assert.deepEqual(subset.selected, ['sparkFast', 'sparkSmall'])
      assert.equal(subset.fullMatrixForTarget, false)
      assert.equal(selectParents(all.selected.toReversed().join(','), host).fullMatrixForTarget, true)

      const helpers = selectHelpers(undefined, host)
      assert.equal(helpers.fullMatrixForTarget, true)
      assert.equal(helpers.selected.length, odin ? 8 : 7)
      assert.equal(helpers.probes.length, odin ? 10 : 9)
      assert.equal(helpers.selected.includes('odin'), odin)
      if (!odin) assert.throws(() => selectHelpers('odin', host))
      assert.equal(selectHelpers(helpers.selected.toReversed().join(','), host).fullMatrixForTarget, true)
    }
  }
  for (const invalid of ['', 'go,', 'rust,rust', 'spark', 'unknown']) {
    assert.throws(() => selectParents(invalid), /Expected distinct supported SDKs/)
  }
})

test('only selects whole helper runtimes and rejects ambiguous or unknown options', () => {
  assert.equal(parseOnly([]), undefined)
  const selection = selectHelpers(parseOnly(['--only', 'bun,spark']))
  assert.deepEqual(selection.selected, ['bun', 'spark'])
  assert.deepEqual(selection.probes.map(p => p.name), ['first', 'second', 'echo', 'status'])
  assert.equal(selection.fullMatrixForTarget, false)
  for (const invalid of ['', 'go,', ',bun', 'bun,bun', 'first', 'echo', 'sparkFast', 'cotton', 'missing']) {
    assert.throws(() => selectHelpers(parseOnly(['--only=' + invalid])), /Expected distinct supported SDKs/)
  }
  for (const args of [['--only'], ['--only', 'bun', '--only', 'spark'], ['--onl', 'bun'], ['bun']]) {
    assert.throws(() => parseOnly(args))
  }
})

test('a single Cottontail helper uses a Bun host and needs no reader or other helper project', t => {
  const root = mkdtempSync(join(tmpdir(), 'helper-project-'))
  t.after(() => cleanup(root))
  const { probes, selected, fullMatrixForTarget } = selectHelpers('cottontail')
  assert.equal(fullMatrixForTarget, false)
  assert.deepEqual(selected, ['cottontail'])
  assert.deepEqual(requiredTools('helpers', selected), { reader: false, zig: false, go: false })
  assert.deepEqual(requiredTools('helpers', ['zig']), { reader: false, zig: true, go: false })
  assert.deepEqual(requiredTools('helpers', ['binary', 'go']), { reader: true, zig: true, go: true })
  assert.deepEqual(requiredTools('parents', selected), { reader: true, zig: true, go: false })
  makeProject(root, '1.2.3', undefined, root, probes)
  const { build } = JSON.parse(readFileSync(join(root, 'electrobun.config.ts'), 'utf8').slice('export default '.length))
  assert.equal(build.mainProcess, 'bun')
  assert.equal(build.bun.entrypoint, 'host.ts')
  assert.deepEqual(Object.keys(build.sidecars), ['cotton'])
  assert.equal(build.sidecars.cotton.mainProcess, 'cottontail')
  assert.deepEqual(readdirSync(join(root, 'workers')), ['cotton'])
  assert.deepEqual(json(join(root, 'cases.json')), probes)
})

test('a filtered bundle needs exactly its own worker files and runtimes', t => {
  const root = mkdtempSync(join(tmpdir(), 'helper-bundle-'))
  t.after(() => cleanup(root))
  const paths = { sidecars: join(root, 'sidecars') }
  const kit = { target: { os: 'linux', arch: 'x64' } }
  const write = (name, value) => {
    const file = join(paths.sidecars, name)
    mkdirSync(dirname(file), { recursive: true })
    writeFileSync(file, value)
  }
  const sidecars = {}
  const check = only => {
    write('sidecars.json', JSON.stringify({ schemaVersion: 1, target: 'linux-x64', sidecars }))
    return verifyHelpers(root, paths, kit, root, selectHelpers(only).probes)
  }
  const launch = { allowArgs: false, env: [] }
  sidecars.zworker = { launch, runtime: 'zig', executable: 'zworker/zworker' + exe }
  write(sidecars.zworker.executable, 'worker')
  assert.deepEqual([...check('zig').expected], [sidecars.zworker.executable])
  sidecars.cotton = { launch, runtime: 'cottontail', executable: '_runtimes/cottontail-cotton/cottontail' + exe, entrypoint: 'cotton/index.js' }
  write(sidecars.cotton.executable, 'runtime')
  write(sidecars.cotton.entrypoint, 'module')
  assert.throws(() => check('zig,cottontail'), /host-bootstrap/)
  write('_runtimes/cottontail-cotton/cottontail-core/host-bootstrap.jsc', '')
  assert.throws(() => check('zig,cottontail'), /nonempty file/)
  write('_runtimes/cottontail-cotton/cottontail-core/host-bootstrap.jsc', 'asset')
  check('zig,cottontail')
  assert.throws(() => check('cottontail'))
  write('_runtimes/bun' + exe, 'unused runtime')
  assert.throws(() => check('zig,cottontail'))
  for (const name of ['first', 'second']) {
    sidecars[name] = { launch, runtime: 'bun', executable: '_runtimes/bun' + exe, entrypoint: name + '/index.js' }
    write(sidecars[name].entrypoint, 'same module')
  }
  assert.throws(() => check('zig,cottontail,bun'))
  write(sidecars.second.entrypoint, 'different module')
  assert.equal(check('zig,cottontail,bun').expected.size, 3)
})

test('dev helper packages preserve a prebuilt binary byte for byte', t => {
  const root = mkdtempSync(join(tmpdir(), 'helper-binary-'))
  t.after(() => cleanup(root))
  const paths = { sidecars: join(root, 'sidecars') }
  const kit = { target: { os: 'macos', arch: 'x64' } }
  const custom = { launch: { allowArgs: true, env: [] }, runtime: 'binary', executable: 'custom/' + reader }
  const check = () => verifyHelpers(root, paths, kit, root, selectHelpers('binary').probes)
  mkdirSync(join(paths.sidecars, 'custom'), { recursive: true })
  writeFileSync(join(paths.sidecars, 'sidecars.json'), JSON.stringify({
    schemaVersion: 1, target: 'macos-x64', sidecars: { custom },
  }))
  writeFileSync(join(paths.sidecars, 'custom/description.txt'), 'Bundled helper companion\n')
  writeFileSync(join(root, reader), Buffer.from([0, 2, 255]))
  const staged = join(paths.sidecars, custom.executable)
  writeFileSync(staged, Buffer.from([0, 2, 255]))
  check()
  writeFileSync(staged, Buffer.from([0, 3, 255]))
  assert.throws(check, /Dev package changed the custom binary/)
})

test('only executables using Cottontail on Windows avoid Unicode paths', () => {
  for (const name of [...selectParents(undefined, { platform: 'linux', arch: 'x64' }).supported, 'helpers']) {
    const narrow = ['helpers', 'cottontail'].includes(name)
    assert.equal(projectPrefix(name, 'win32').includes('雪'), !narrow)
    for (const os of ['darwin', 'linux']) assert.match(projectPrefix(name, os), / 雪 /)
  }
})

// Independent transcript from a parent launch. Every phase must contain all
// adapters in order, correct UTF-8 transfer sizes and retired handles.
function transcript() {
  const marker = (name, value) => ({ name, code: 0, stdin: 0, stdout: Buffer.byteLength(value), stderr: 0, retired: true })
  const rows = [
    { name: 'echo', code: 0, stdin: 65557, stdout: 65557, stderr: 15, retired: true },
    { ...marker('status', ''), code: 29 },
    marker('first', 'first Bun helper\n'),
    marker('second', 'second Bun helper\n'),
    marker('cotton', 'Cottontail helper\n'),
    marker('zworker', 'Zig helper'),
    marker('rworker', 'Rust helper'),
    marker('gworker', 'Go helper'),
    ...(hasOdin() ? [marker('oworker', 'Odin helper')] : []),
    { name: 'custom', code: 17, stdin: 65557, stdout: 65557, stderr: 15, retired: true },
  ]
  const results = rows.map(row => 'HELPER_OK ' + JSON.stringify(row))
  return [...results, 'PASS packaged-helper matrix ' + rows.length].join('\r\n')
}

test('helper launch evidence is independent across phases and rejects partial or duplicate output', () => {
  const output = transcript()
  const summary = { phases: [] }
  for (const phase of ['launch', 'restart']) verifyResults(output, phase, summary)
  assert.deepEqual(summary.phases.map(row => row.phase), ['launch', 'restart'])
  assert.deepEqual(summary.phases[0].rows, summary.phases[1].rows)
  for (const bad of [
    output.slice(output.indexOf('\n') + 1), output + '\n' + output,
    output.replace('"retired":true', '"retired":false'),
    output.replace('"stderr":15', '"stderr":14'),
    output.replace('"code":29', '"code":0'),
    output.replace('PASS packaged-helper matrix', 'FAILED'),
    output + '\nHELPER_FAILED custom',
  ]) assert.throws(() => verifyResults(bad, 'restart', { phases: [] }))
})

test('Cottontail evidence stays scoped to the requested run across launch and restart', () => {
  const { probes } = selectHelpers('cottontail')
  const full = transcript()
  const cotton = full.split('\r\n').find(line => line.includes('"cotton"'))
  const output = cotton + '\nPASS packaged-helper matrix 1'
  const summary = { phases: [] }
  verifyResults(output, 'launch', summary, probes)
  verifyResults(output, 'restart', summary, probes)
  assert.deepEqual(summary.phases.map(p => [p.phase, p.rows[0].name]), [['launch', 'cotton'], ['restart', 'cotton']])
  assert.throws(() => verifyResults(output, 'launch', { phases: [] }))
  assert.throws(() => verifyResults(full, 'launch', { phases: [] }, probes))
  for (const bad of [cotton, output.replace('matrix 1', 'matrix 2'), output.replace('"retired":true', '"retired":false')]) {
    assert.throws(() => verifyResults(bad, 'restart', { phases: summary.phases.slice(0, 1) }, probes))
  }
})

test('CI omits Cottontail on both axes and cannot opt back in through --only', () => {
  const env = { ELECTROBUN_CI_EXCLUDE_COTTONTAIL: '1' }
  for (const platform of ['win32', 'darwin', 'linux']) {
    for (const arch of ['x64', 'arm64']) {
      const host = { platform, arch }
      const all = selectParents(undefined, host)
      const ci = selectParents(undefined, host, env)
      assert.equal(ci.fullMatrixForTarget, false)
      assert.deepEqual(ci.selected, all.selected.filter(name => name !== 'cottontail'))
      assert.throws(() => selectParents('bun,cottontail', host, env), /Expected distinct/)
      const helpers = selectHelpers(undefined, host, env)
      assert.equal(helpers.fullMatrixForTarget, false)
      assert.deepEqual(helpers.selected, helpers.supported.filter(name => name !== 'cottontail'))
      assert.throws(() => selectHelpers('cottontail', host, env), /Expected distinct/)
      assert.throws(() => selectHelpers('bun,cottontail', host, env), /Expected distinct/)
    }
  }
  const { probes } = selectHelpers(undefined, undefined, env)
  assert.deepEqual(probes, selectHelpers().probes.filter(p => p.name !== 'cotton'))
  const full = transcript()
  const filtered = full.split('\r\n').filter(line => !line.includes('"cotton"')).join('\r\n')
    .replace(/matrix \d+$/, 'matrix ' + probes.length)
  const summary = { phases: [] }
  verifyResults(filtered, 'launch', summary, probes)
  assert.equal(summary.phases[0].rows.length, probes.length)
  assert.throws(() => verifyResults(full, 'launch', { phases: [] }, probes))
  assert.throws(() => verifyResults(filtered, 'launch', { phases: [] }))
})
