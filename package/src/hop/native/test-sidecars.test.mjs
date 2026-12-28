import assert from 'node:assert/strict'
import { existsSync, mkdirSync, mkdtempSync, unlinkSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import test from 'node:test'
import { bundlePaths, removeFixture, verifyBundle } from './test-sidecars.mjs'

function write(path, text = 'fixture') {
  mkdirSync(dirname(path), { recursive: true })
  writeFileSync(path, text)
}

test('cleaning a Unicode project removes its tree and preserves siblings', async t => {
  const root = mkdtempSync(join(tmpdir(), 'sidecar-test-'))
  t.after(() => removeFixture(root))
  const project = join(root, 'App 雪')
  const other = join(root, 'App 雪 sibling', 'main.wasm')
  write(join(project, 'Resources', 'main.wasm'))
  write(other)
  await removeFixture(project)
  assert.equal(existsSync(project), false)
  assert.equal(existsSync(other), true)
  await removeFixture(project)
})

for (const [os, bin, ext, supervisor, exe] of [
  ['macos', 'MacOS', 'dylib', 'libElectrobunSidecars.dylib', ''],
  ['linux', 'bin', 'so', 'libElectrobunSidecars.so', ''],
  ['win', 'bin', 'dll', 'ElectrobunSidecars.dll', '.exe'],
]) {
  test(os + ' checks both Spark modes, target-specific workers and a separate RPC bundle', t => {
    const root = mkdtempSync(join(tmpdir(), 'sidecars 雪 '))
    t.after(() => removeFixture(root))
    const target = { os, arch: 'arm64' }
    const paths = bundlePaths(root, target)
    const base = join(root, 'build', 'dev-' + os + '-arm64',
      os === 'macos' ? 'Sidecar Probe-dev.app/Contents' : 'SidecarProbe-dev')
    const resources = join(base, 'Resources')
    const sidecars = join(resources, 'sidecars')
    write(join(base, bin, 'launcher' + exe))
    write(join(base, bin, supervisor))
    const entries = {
      echo: { runtime: 'spark', executable: '_runtimes/spark' + exe, entrypoint: 'echo/main.wasm' },
      linger: { runtime: 'bun', executable: '_runtimes/bun' + exe, entrypoint: 'linger/index.js' },
      witness: { runtime: 'binary', executable: 'witness/witness' + exe },
    }
    for (const worker of Object.values(entries)) {
      write(join(sidecars, worker.executable))
      if (worker.entrypoint) write(join(sidecars, worker.entrypoint))
    }
    const manifest = (helpers, platform = os + '-arm64') => write(join(sidecars, 'sidecars.json'),
      JSON.stringify({ schemaVersion: 1, target: platform, sidecars: helpers }))
    manifest(entries)
    write(join(resources, 'build.json'), '{}')
    write(join(resources, 'main.wasm'))
    verifyBundle(paths, target, 'releaseSmall')
    if (os !== 'win') {
      assert.throws(() => verifyBundle(paths, target, 'releaseSmall', 1), /supervisor protocol/)
      write(join(resources, 'build.json'), '{"sidecarOwnerVersion":1}')
      verifyBundle(paths, target, 'releaseSmall', 1)
      assert.throws(() => verifyBundle(paths, target, 'releaseSmall'), /supervisor protocol/)
      write(join(resources, 'build.json'), '{}')
    }
    assert.throws(() => verifyBundle(paths, target, 'releaseFast'))
    write(join(base, bin, 'spark-guest.' + ext))
    assert.throws(() => verifyBundle(paths, target, 'releaseSmall'))
    unlinkSync(join(resources, 'main.wasm'))
    verifyBundle(paths, target, 'releaseFast')
    manifest(entries, os + '-x64')
    assert.throws(() => verifyBundle(paths, target, 'releaseFast'))
    manifest(entries)
    unlinkSync(join(sidecars, entries.echo.executable))
    assert.throws(() => verifyBundle(paths, target, 'releaseFast'), /Missing _runtimes/)
    const reader = { runtime: 'binary', executable: 'reader/reader' + exe }
    manifest({ reader })
    assert.throws(() => verifyBundle(paths, target), /Missing reader/)
    write(join(sidecars, reader.executable))
    verifyBundle(paths, target)
  })
}
