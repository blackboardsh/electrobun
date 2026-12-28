import assert from 'node:assert/strict'
import test from 'node:test'
import { hasOdin, projectPrefix } from './common.mjs'
import { selectParents } from './parents.mjs'
import { selectHelpers, verifyResults } from './helpers.mjs'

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
    }
  }
  for (const invalid of ['', 'go,', 'rust,rust', 'spark', 'unknown']) {
    assert.throws(() => selectParents(invalid), /Expected distinct supported SDKs/)
  }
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
    }
  }
  const probes = selectHelpers(env)
  assert.deepEqual(probes, selectHelpers({}).filter(p => p.name !== 'cotton'))
  const full = transcript()
  const filtered = full.split('\r\n').filter(line => !line.includes('"cotton"')).join('\r\n')
    .replace(/matrix \d+$/, 'matrix ' + probes.length)
  const summary = { phases: [] }
  verifyResults(filtered, 'launch', summary, probes)
  assert.equal(summary.phases[0].rows.length, probes.length)
  assert.throws(() => verifyResults(full, 'launch', { phases: [] }, probes))
  assert.throws(() => verifyResults(filtered, 'launch', { phases: [] }))
})
