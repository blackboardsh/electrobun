import test from 'node:test'
import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { pack, plan, restore } from './cache.mjs'

const cli = join(import.meta.dirname, 'cache.mjs')
const expected = () => '3.12.10 win-amd64'

function fixture(t) {
  const root = mkdtempSync(join(tmpdir(), 'desktop Python '))
  t.after(() => rmSync(root, { recursive: true, force: true }))
  const env = { ...process.env, RUNNER_TEMP: root, RUNNER_TOOL_CACHE: join(root, 'worker'), AGENT_TOOLSDIRECTORY: '' }
  const target = plan(env)
  const seed = plan({ ...env, AGENT_TOOLSDIRECTORY: join(root, 'seed') })
  const binary = join(seed.prefix, 'x64', 'python.exe')
  mkdirSync(join(seed.prefix, 'x64', 'Lib'), { recursive: true })
  writeFileSync(binary, 'fixture')
  writeFileSync(join(seed.prefix, 'x64', 'Lib', 'fixture.py'), 'pass')
  writeFileSync(join(seed.prefix, 'x64.complete'), '')
  return { env, seed, target, binary }
}

test('exact key transfers the installed tree and marker to another worker before setup-python', t => {
  const { seed, target, binary } = fixture(t)
  assert.equal(target.key, 'desktop-windows-11-arm-cpython-x64-3.12.10-v1')
  assert.equal(seed.key, target.key)
  assert.notEqual(seed.prefix, target.prefix)
  pack(seed, binary, expected)
  mkdirSync(join(target.prefix, 'arm64'), { recursive: true })
  writeFileSync(join(target.prefix, 'arm64', 'python.exe'), 'native')
  assert.equal(restore(target, exe => {
    assert.equal(readFileSync(exe, 'utf8'), 'fixture')
    assert.equal(existsSync(join(target.prefix, 'x64.complete')), false)
    return expected()
  }), true)
  assert.equal(readFileSync(join(target.prefix, 'x64', 'Lib', 'fixture.py'), 'utf8'), 'pass')
  assert.equal(readFileSync(join(target.prefix, 'x64.complete'), 'utf8'), '')
  assert.equal(readFileSync(join(target.prefix, 'arm64', 'python.exe'), 'utf8'), 'native')
  assert.equal(restore(target, assert.fail), false)
})

test('never overlay an existing directory or marker, including partial installations', t => {
  const { env, target } = fixture(t)
  for (const name of ['x64', 'x64.complete']) {
    const path = join(target.prefix, name)
    mkdirSync(target.prefix, { recursive: true })
    if (name === 'x64') mkdirSync(path)
    else writeFileSync(path, 'present')
    assert.equal(plan(env).key, '')
    assert.equal(plan(env).version, '3.12.10')
    assert.equal(restore(target, assert.fail), false)
    assert.deepEqual(readdirSync(target.prefix), [name])
    rmSync(path, { recursive: true })
  }
})

test('reject mismatched seed, version, architecture or failing Tk without publishing a partial install', t => {
  const { seed, target, binary } = fixture(t)
  assert.throws(() => pack(seed, join(seed.prefix, 'arm64', 'python.exe'), expected), /expected x64/)
  assert.throws(() => pack(seed, binary, () => '3.12.10 win-arm64'), /architecture/)
  assert.equal(existsSync(seed.archive), false)
  pack(seed, binary, expected)
  for (const identity of ['3.12.9 win-amd64', '3.12.10 win-arm64']) {
    assert.throws(() => restore(target, () => identity), /version or architecture/)
    assert.deepEqual(readdirSync(target.prefix), [])
  }
  assert.throws(() => restore(target, () => { throw Error('Tk failed') }), /Tk failed/)
  assert.deepEqual(readdirSync(target.prefix), [])
})

test('failed extraction and a missing completion marker fall through to setup-python, tags cannot seed', t => {
  const { seed, target, env, binary } = fixture(t)
  const command = mode => spawnSync(process.execPath, [cli, mode], { env, encoding: 'utf8' })
  for (const badArchive of ['truncated', 'missing marker']) {
    if (badArchive === 'truncated') writeFileSync(target.archive, 'invalid archive')
    else {
      const tar = process.platform === 'win32' ? join(process.env.SystemRoot, 'System32', 'tar.exe') : 'tar'
      execFileSync(tar, ['-cf', target.archive, '-C', seed.prefix, 'x64'])
    }
    const result = command('restore')
    assert.equal(result.status, 0, result.stderr)
    assert.match(result.stderr, /setup-python will install normally/)
    assert.deepEqual(readdirSync(target.prefix), [])
  }
  env.PYTHON_EXE = binary
  env.GITHUB_REF = 'refs/tags/v1.2.3'
  const result = command('pack')
  assert.notEqual(result.status, 0)
  assert.match(result.stderr, /Only main/)
})

test('both desktop workflows retain setup-python and the main toolchain warmer alone opts into seeding', () => {
  const read = path => readFileSync(join(import.meta.dirname, path), 'utf8').replaceAll('\r\n', '\n')
  const action = read('action.yml')
  assert.match(action, /if: inputs.seed == 'true' && github.ref == 'refs\/heads\/main'.*\n\s+uses: actions\/cache\/save@/)
  assert.doesNotMatch(action, /restore-keys:/)
  const use = 'uses: ./.github/actions/windows-arm-desktop-python'
  for (const workflow of ['desktop-smoke.yml', 'source-desktop-smoke.yml']) {
    const source = read('../../workflows/' + workflow)
    assert.match(source, /if: matrix.runner == 'windows-11-arm' && runner.environment == 'github-hosted'\n\s+id: desktop-python/)
    assert.ok(source.includes(use) && source.indexOf(use) < source.indexOf('uses: actions/setup-python@v6'))
    assert.ok(source.includes("python-version: ${{ steps.desktop-python.outputs.version || '3.12' }}"))
    assert.ok(source.includes('architecture: ${{ matrix.python }}'))
  }
  const warm = read('../../workflows/zig-cache.yml')
  assert.ok(warm.includes("if: inputs.vendor_only != true && matrix.runner == 'windows-11-arm' && runner.environment == 'github-hosted'\n        " + use + "\n        with:\n          seed: 'true'"))
})
