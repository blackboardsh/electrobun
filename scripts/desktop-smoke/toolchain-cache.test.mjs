import assert from 'node:assert/strict';
import test from 'node:test';
import { mkdtempSync, mkdirSync, readFileSync, readdirSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createToolchainCache, fingerprintToolchain, stageManagedZig } from './toolchain-cache.mjs';
import { createSmokeScratch } from './run.mjs';

const platform = `${{ darwin: 'macos', win32: 'windows', linux: 'linux' }[process.platform]}-${process.arch}`;
const compiler = process.platform === 'win32' ? 'zig.exe' : 'zig';
const fixture = action => {
  const root = mkdtempSync(join(tmpdir(), 'eb-smoke-cache-test-'));
  try { return action(root); }
  finally { rmSync(root, { recursive: true, force: true }); }
};
function setup(root, name, overrides = {}) {
  const scratch = join(root, name), output = join(scratch, 'artifacts'), env = { LOCALAPPDATA: '/unchanged/identity' };
  mkdirSync(output, { recursive: true });
  const options = { root: join(root, 'volume'), platform, hutchVersion: '0.31.0', hutchHome: join(scratch, 'hutch-home'),
    output, env, provenance: { version: name, ref: `refs/tags/${name}`, runId: name }, log() {}, ...overrides };
  return { options, env, cache: createToolchainCache(options) };
}
function install(options, version = '0.17.0') {
  const root = join(options.hutchHome, 'toolchains', 'zig', version, options.platform);
  mkdirSync(join(root, 'lib'), { recursive: true });
  writeFileSync(join(root, '.hutch-toolchain'), version);
  writeFileSync(join(root, compiler), 'compiler', { mode: 0o755 });
  writeFileSync(join(root, 'lib', 'std.zig'), 'standard library');
  return root;
}
const snapshot = (root, version = '0.17.0') => join(root, 'volume', 'snapshots-v1', '0.31.0', platform, 'zig', version);

test('toolchains persist across release tags while releases, npm, registrations and apps stay fresh', () => fixture(root => {
  const cold = setup(root, 'beta.19');
  cold.cache.restore();
  const original = install(cold.options);
  for (const path of ['releases/electrobun/published', 'state/projects/project.json', 'npm/package.json']) {
    mkdirSync(join(cold.options.hutchHome, path, '..'), { recursive: true });
    writeFileSync(join(cold.options.hutchHome, path), 'must stay fresh');
  }
  cold.cache.save();
  assert.equal(cold.cache.report.save[0].status, 'saved');
  const warm = setup(root, 'beta.20');
  warm.cache.restore();
  assert.equal(warm.cache.report.restore[0].status, 'hit');
  assert.equal(warm.cache.report.restore[0].origin.version, 'beta.19');
  assert.deepEqual(warm.cache.report.previous, cold.options.provenance);
  assert.deepEqual(readdirSync(warm.options.hutchHome), ['toolchains']);
  const restored = join(warm.options.hutchHome, 'toolchains/zig/0.17.0', platform);
  assert.equal(realpathSync(restored), realpathSync(warm.options.hutchHome) + restored.slice(warm.options.hutchHome.length));
  assert.deepEqual(fingerprintToolchain(original), fingerprintToolchain(restored));
  writeFileSync(join(restored, compiler), 'mutated disposable input');
  assert.equal(readFileSync(join(snapshot(root), 'payload', compiler), 'utf8'), 'compiler', 'materialized inputs must not share writable files');
  warm.cache.save();
  assert.equal(warm.cache.report.save.length, 0, 'restored snapshots need no second hash/copy');
}));

test('Hutch versions and target architectures have separate snapshots', () => fixture(root => {
  const cold = setup(root, 'cold'); install(cold.options); cold.cache.save();
  const otherHutch = setup(root, 'other-hutch', { hutchVersion: '0.32.0' });
  otherHutch.cache.restore();
  assert.equal(otherHutch.cache.report.restore.length, 0);
  const otherArch = setup(root, 'other-arch', { platform: platform.endsWith('arm64') ? platform.replace('arm64', 'x64') : platform.replace('x64', 'arm64') });
  otherArch.cache.restore();
  assert.equal(otherArch.cache.report.restore.length, 0);
}));

for (const damage of ['missing-completion', 'wrong-version', 'corrupt-library']) {
  test(`${damage} snapshot falls back to a fresh installation`, () => fixture(root => {
    const cold = setup(root, 'cold'); install(cold.options); cold.cache.save();
    const path = snapshot(root);
    if (damage === 'missing-completion') rmSync(join(path, 'complete.json'));
    if (damage === 'wrong-version') {
      const manifest = JSON.parse(readFileSync(join(path, 'complete.json'), 'utf8'));
      manifest.version = '0.16.0'; writeFileSync(join(path, 'complete.json'), JSON.stringify(manifest));
    }
    if (damage === 'corrupt-library') writeFileSync(join(path, 'payload/lib/std.zig'), 'corrupt');
    const warm = setup(root, 'warm'); warm.cache.restore();
    assert.equal(warm.cache.report.restore[0].status, 'miss');
    const repaired = install(warm.options); warm.cache.save();
    const next = setup(root, 'next'); next.cache.restore();
    assert.equal(next.cache.report.restore[0].status, 'hit');
    assert.equal(readFileSync(join(repaired, 'lib/std.zig'), 'utf8'), 'standard library');
  }));
}

test('unfinished installs and non-toolchain state are never saved', () => fixture(root => {
  const cold = setup(root, 'cold');
  const incomplete = install(cold.options); rmSync(join(incomplete, '.hutch-toolchain'));
  const bun = join(cold.options.hutchHome, 'toolchains/bun/1.4.4', platform);
  mkdirSync(bun, { recursive: true }); writeFileSync(join(bun, '.hutch-toolchain'), '1.4.4');
  cold.cache.save();
  assert.deepEqual(cold.cache.report.save.map(({ kind, status }) => ({ kind, status })), [{ kind: 'zig', status: 'miss' }]);
}));

test('existing disposable toolchain directories are not overwritten on restore', () => fixture(root => {
  const cold = setup(root, 'cold'); install(cold.options); cold.cache.save();
  const warm = setup(root, 'warm'), existing = install(warm.options);
  writeFileSync(join(existing, compiler), 'existing compiler');
  warm.cache.restore();
  assert.equal(readFileSync(join(existing, compiler), 'utf8'), 'existing compiler');
  assert.equal(warm.cache.report.restore[0].status, 'miss');
}));

test('only Zig global and Go compiler caches persist, leaving other XDG data disposable', () => fixture(root => {
  const cold = setup(root, 'cold');
  assert.equal(cold.env.LOCALAPPDATA, '/unchanged/identity');
  assert.equal(cold.env.GOCACHE, join(root, 'volume/compiler-v1', platform, 'go'));
  if (process.platform !== 'win32') {
    assert.equal(realpathSync(join(cold.env.XDG_CACHE_HOME, 'zig')), realpathSync(cold.cache.report.compilerCaches.zig));
    mkdirSync(join(cold.env.XDG_CACHE_HOME, 'application'), { recursive: true });
    writeFileSync(join(cold.env.XDG_CACHE_HOME, 'application/stale'), 'not shared');
    const warm = setup(root, 'warm');
    assert.deepEqual(readdirSync(warm.env.XDG_CACHE_HOME), ['zig']);
  }
}));

test('internal relative library links remain valid and external links are rejected', { skip: process.platform === 'win32' }, () => fixture(root => {
  const cold = setup(root, 'cold'), source = install(cold.options);
  symlinkSync('std.zig', join(source, 'lib/alias.zig'));
  cold.cache.save();
  const warm = setup(root, 'warm'); warm.cache.restore();
  assert.equal(warm.cache.report.restore[0].status, 'hit');
  writeFileSync(join(root, 'outside'), 'outside');
  symlinkSync(join(root, 'outside'), join(source, 'external'));
  assert.throws(() => fingerprintToolchain(source), /escapes snapshot/);
}));

test('linked cache families miss safely instead of following other stores', { skip: process.platform === 'win32' }, () => fixture(root => {
  const cold = setup(root, 'cold');
  const base = join(root, 'volume/snapshots-v1/0.31.0', platform);
  symlinkSync(root, join(base, 'zig'));
  cold.cache.restore();
  assert.equal(cold.cache.report.restore[0].status, 'miss');
}));

test('stable cache scratch starts empty and collisions get a fresh path without deleting old state', () => fixture(root => {
  const first = createSmokeScratch(root, true);
  assert.equal(first, join(root, 'ebs-cache'));
  assert.deepEqual(readdirSync(first), []);
  writeFileSync(join(first, 'existing-app'), 'previous state');
  const second = createSmokeScratch(root, true);
  assert.notEqual(first, second); assert.deepEqual(readdirSync(second), []);
  assert.equal(readFileSync(join(first, 'existing-app'), 'utf8'), 'previous state');
}));

test('unavailable cache setup leaves the ordinary compiler environment unchanged', () => fixture(root => {
  const env = { GOCACHE: '/original/go', XDG_CACHE_HOME: '/original/xdg' };
  const snapshot = { ...env };
  mkdirSync(join(root, 'volume/compiler-v1', platform), { recursive: true });
  writeFileSync(join(root, 'volume/compiler-v1', platform, 'go'), 'cannot create a directory');
  assert.throws(() => setup(root, 'unavailable', { env }), /EEXIST/);
  assert.deepEqual(env, snapshot);
}));

test('hosted smoke imports only an exact managed compiler into an isolated home', () => fixture(root => {
  const { options } = setup(root, 'host');
  const source = install(options);
  const fresh = join(root, 'fresh');
  writeFileSync(join(options.hutchHome, 'unrelated'), 'private');
  stageManagedZig(source, fresh, platform);
  assert.deepEqual(readdirSync(fresh), ['toolchains']);
  writeFileSync(join(fresh, 'toolchains', 'zig', '0.17.0', platform, compiler), 'changed');
  assert.equal(readFileSync(join(source, compiler), 'utf8'), 'compiler');
  writeFileSync(join(source, '.hutch-toolchain'), '0.16.0');
  assert.throws(() => stageManagedZig(source, fresh, platform), /Unexpected Zig cache path/);
}));
