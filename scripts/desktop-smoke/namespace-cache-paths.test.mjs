import test from 'node:test';
import assert from 'node:assert/strict';
import { win32 } from 'node:path';
import { resolveSmokeCachePaths } from './namespace-cache-paths.mjs';

const environment = { ProgramData: 'C:\\ProgramData', NSC_CACHE_PATH: 'K:\\cache' };
const path = 'C:\\ProgramData\\Electrobun-CI-Cache\\desktop-smoke';
const target = 'K:\\cache\\paths\\desktop-smoke';
function filesystem({ cacheRoot = environment.NSC_CACHE_PATH, cacheTarget = target, junction = true, directory = true } = {}) {
  return {
    lstatSync: () => ({ isSymbolicLink: () => junction }),
    realpathSync: value => value === path ? cacheTarget : cacheRoot,
    statSync: () => ({ isDirectory: () => directory }),
  };
}

test('grants are confined to the canonical dedicated subtree and traversal ancestors', () => {
  assert.deepEqual(resolveSmokeCachePaths(path, environment, filesystem()), {
    path, root: environment.NSC_CACHE_PATH, target,
    ancestors: ['K:\\cache\\paths', 'K:\\cache'],
  });
});

test('volume root, sibling-prefix confusion and escaped junction targets are rejected', () => {
  for (const cacheTarget of ['K:\\cache', 'K:\\cache-other\\desktop-smoke', 'C:\\Windows', 'L:\\cache\\desktop-smoke']) {
    assert.throws(() => resolveSmokeCachePaths(path, environment, filesystem({ cacheTarget })), /strictly inside/);
  }
});

test('caller cannot select another mounted directory or an ordinary local folder', () => {
  assert.throws(() => resolveSmokeCachePaths('C:\\ProgramData\\Electrobun-CI-Cache\\zig-global', environment, filesystem()), /Unexpected/);
  assert.throws(() => resolveSmokeCachePaths(path, environment, filesystem({ junction: false })), /junction/);
  assert.throws(() => resolveSmokeCachePaths(path, environment, filesystem({ directory: false })), /directory/);
});

test('ambiguous, remote and device paths never reach filesystem or ACL operations', () => {
  const noFilesystem = new Proxy({}, { get() { throw new Error('filesystem was accessed'); } });
  for (const invalid of ['\\\\server\\share', '\\\\?\\C:\\ProgramData', 'C:relative', 'C:\\a\\..\\b', 'C:\\a.\\b', 'C:\\nul\\x', 'C:\\a:stream', 'C:\\a\n']) {
    assert.throws(() => resolveSmokeCachePaths(invalid, environment, noFilesystem), /Windows path|component|Invalid/);
    assert.throws(() => resolveSmokeCachePaths(path, { ...environment, ProgramData: invalid }, noFilesystem), /Windows path|component|Invalid/);
  }
});

test('native realpath extended local drive output and case differences are accepted', () => {
  const fs = filesystem();
  fs.realpathSync = () => { throw new Error('expected native realpath'); };
  fs.realpathSync.native = value => value === path ? '\\\\?\\k:\\CACHE\\paths\\desktop-smoke' : '\\\\?\\K:\\cache';
  const result = resolveSmokeCachePaths(path, environment, fs);
  assert.equal(result.target, 'k:\\CACHE\\paths\\desktop-smoke');
  assert.equal(result.ancestors.at(-1).toLowerCase(), 'k:\\cache');
});

test('resolved volume roots are used rather than the original mount spelling', () => {
  const result = resolveSmokeCachePaths(path, environment, filesystem({ cacheRoot: 'L:\\real-volume', cacheTarget: 'L:\\real-volume\\retained' }));
  assert.equal(result.target, 'L:\\real-volume\\retained');
  assert.deepEqual(result.ancestors, ['L:\\real-volume']);
  assert.equal(win32.dirname(result.target), result.root);
});
