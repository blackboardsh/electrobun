import assert from 'node:assert/strict';
import * as fs from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { cachePaths, initializePaths, inspectCache, main, readProvenance, runTimed, writeProvenance } from './cache.mjs';

function fixture(t) {
  const root = fs.mkdtempSync(join(tmpdir(), 'electrobun-ui-cache-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  return { root, ...cachePaths(root) };
}

const provenance = {
  schema: 1, status: 'success', ref: 'refs/tags/v2.0.9-beta.19', sha: 'a'.repeat(40),
  runId: '123', runAttempt: '1', zigVersion: '0.17.0', platform: 'linux', arch: 'arm64',
  completedAt: '2026-12-05T00:00:00.000Z',
};

test('cache setup keeps runtime scratch ordinary and apart from both compiler caches', (t) => {
  const f = fixture(t);
  initializePaths(f.root);
  fs.mkdirSync(f.local);
  fs.writeFileSync(join(f.local, 'compiler-object'), 'cached');
  initializePaths(f.root);
  assert.equal(fs.readFileSync(join(f.local, 'compiler-object'), 'utf8'), 'cached');
  assert.equal(fs.lstatSync(f.runtime).isSymbolicLink(), false);
  assert.deepEqual(fs.readdirSync(f.runtime), []);
  assert.equal(fs.existsSync(join(f.project, 'zig-out-small')), false);
  assert.equal(fs.existsSync(f.global), false, 'the mounting action owns the final global path');
});

test('runtime scratch left by an earlier execution cannot silently be reused', (t) => {
  const f = fixture(t);
  initializePaths(f.root);
  fs.writeFileSync(join(f.runtime, 'stale-test-fixture'), 'stale');
  assert.throws(() => initializePaths(f.root), /must start empty/);
});

test('runtime scratch cannot reside in a linked compiler cache directory', (t) => {
  const f = fixture(t);
  const storage = join(f.root, 'volume');
  fs.mkdirSync(storage);
  fs.mkdirSync(f.project, { recursive: true });
  fs.symlinkSync(storage, join(f.project, '.zig-cache'), process.platform === 'win32' ? 'junction' : 'dir');
  assert.throws(() => initializePaths(f.root), /ordinary directory/);
});

test('a different release ref can observe previous successful cache provenance and objects', (t) => {
  const f = fixture(t);
  fs.mkdirSync(join(f.global, 'o', 'cached-build-system'), { recursive: true });
  assert.equal(inspectCache(f.global).previous, null);
  writeProvenance(f.global, provenance);
  const warm = inspectCache(f.global);
  assert.deepEqual(warm.previous, provenance);
  assert.equal(warm.objectDirectories, 1);
  const next = { ...provenance, ref: 'refs/tags/v2.0.9-beta.20', runId: '456' };
  writeProvenance(f.global, next);
  assert.deepEqual(readProvenance(f.global), next);
  assert.deepEqual(fs.readdirSync(f.global).sort(), ['electrobun-ui-cache-provenance.json', 'o']);
});

test('invalid or failed provenance is not presented as a successful cache hit', (t) => {
  const f = fixture(t);
  fs.mkdirSync(f.global, { recursive: true });
  writeProvenance(f.global, { ...provenance, status: 'failed' });
  assert.equal(readProvenance(f.global), null);
  fs.writeFileSync(join(f.global, 'electrobun-ui-cache-provenance.json'), '{truncated');
  assert.equal(readProvenance(f.global), null);
});

test('initialization replaces setup-zig defaults through GitHub environment outputs', (t) => {
  const f = fixture(t);
  const output = join(f.root, 'outputs');
  const environment = join(f.root, 'environment');
  assert.equal(main(['initialize'], {
    GITHUB_WORKSPACE: f.root, RUNNER_NAME: 'nsc-runner-test', NSC_CACHE_PATH: join(f.root, 'volume'),
    GITHUB_ENV: environment, GITHUB_OUTPUT: output,
    ZIG_GLOBAL_CACHE_DIR: join(f.root, '.zig-cache'), ZIG_LOCAL_CACHE_DIR: join(f.root, '.zig-cache'),
  }), 0);
  assert.equal(fs.readFileSync(environment, 'utf8'),
    `ZIG_GLOBAL_CACHE_DIR=${f.global}\nZIG_LOCAL_CACHE_DIR=${f.local}\nELECTROBUN_NAMESPACE_UI_CACHE=1\n`);
  assert.equal(fs.readFileSync(output, 'utf8'), `zig-global=${f.global}\nzig-local=${f.local}\n`);
});

test('cache setup rejects a non-Namespace worker or environment overwrite', (t) => {
  const f = fixture(t);
  assert.throws(() => main(['initialize'], { GITHUB_WORKSPACE: f.root, RUNNER_NAME: 'self-hosted' }), /Namespace runner/);
  assert.throws(() => main(['prepare'], {
    GITHUB_WORKSPACE: f.root, RUNNER_NAME: 'nsc-runner-test', NSC_CACHE_PATH: join(f.root, 'volume'),
    ZIG_GLOBAL_CACHE_DIR: f.global, ZIG_LOCAL_CACHE_DIR: join(f.root, '.zig-cache'),
  }), /directories were changed/);
});

test('timed commands preserve failures rather than turning a failed test green', () => {
  const result = runTimed(process.execPath, ['-e', 'process.exit(17)']);
  assert.equal(result.exitCode, 17);
  assert.equal(typeof result.seconds, 'number');
  assert.ok(result.seconds >= 0);
});
