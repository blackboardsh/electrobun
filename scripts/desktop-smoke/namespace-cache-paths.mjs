import * as fs from 'node:fs';
import { win32, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

function localPath(value, label, canonical = false) {
  if (typeof value !== 'string' || /[\x00-\x1f\x7f]/.test(value)) throw new Error(`Invalid ${label}`);
  if (canonical && /^\\\\\?\\[a-z]:\\/i.test(value)) value = value.slice(4);
  if (!/^[a-z]:[\\/]/i.test(value) || /[:<>"|?*]/.test(value.slice(2))) throw new Error(`${label} must be a local absolute Windows path`);
  const parts = value.slice(3).split(/[\\/]+/).filter(Boolean);
  if (parts.some(part => part === '.' || part === '..' || /[. ]$/.test(part) || /^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)/i.test(part))) {
    throw new Error(`Ambiguous ${label} component`);
  }
  const normalized = win32.normalize(value);
  return normalized.length > 3 ? normalized.replace(/\\+$/, '') : normalized;
}

const same = (a, b) => a.toLowerCase() === b.toLowerCase();
const descendant = (path, root) => !same(path, root) && path.toLowerCase().startsWith(`${root.replace(/\\+$/, '')}\\`.toLowerCase());

// Resolve the action-created junction before touching any ACL. Keep the only
// writable grant below Namespace's volume and at our fixed, dedicated mount.
export function resolveSmokeCachePaths(cachePath, environment = process.env, filesystem = fs) {
  const path = localPath(cachePath, 'cache path');
  const expected = win32.join(localPath(environment.ProgramData, 'ProgramData'), 'Electrobun-CI-Cache', 'desktop-smoke');
  if (!same(path, expected)) throw new Error('Unexpected desktop smoke cache mount');
  if (!filesystem.lstatSync(path).isSymbolicLink()) throw new Error('Desktop smoke cache mount must be a junction');
  const canonical = (value, label) => {
    const target = localPath(filesystem.realpathSync.native ? filesystem.realpathSync.native(value) : filesystem.realpathSync(value), label, true);
    if (!filesystem.statSync(target).isDirectory()) throw new Error(`${label} must be a directory`);
    return target;
  };
  const root = canonical(localPath(environment.NSC_CACHE_PATH, 'NSC_CACHE_PATH'), 'cache root');
  const target = canonical(path, 'cache target');
  if (!descendant(target, root)) throw new Error('Cache target must be strictly inside NSC_CACHE_PATH');
  const ancestors = [];
  for (let parent = win32.dirname(target); ; parent = win32.dirname(parent)) {
    if (!same(parent, root) && !descendant(parent, root)) throw new Error('Cache ancestry escaped NSC_CACHE_PATH');
    ancestors.push(parent);
    if (same(parent, root)) break;
  }
  return { path, root, target, ancestors };
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  if (process.platform !== 'win32' || process.argv.length !== 3) throw new Error('Expected Windows and one cache path');
  process.stdout.write(`${JSON.stringify(resolveSmokeCachePaths(process.argv[2]))}\n`);
}
