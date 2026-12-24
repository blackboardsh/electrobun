import assert from 'node:assert/strict';
import { createHash, randomUUID } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { closeSync, existsSync, lstatSync, mkdirSync, openSync, readFileSync, readlinkSync, readSync,
  readdirSync, realpathSync, renameSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { dirname, isAbsolute, join, relative, sep } from 'node:path';

const schema = 1;
const kinds = ['zig', 'rust', 'go'];
const platforms = ['linux-x64', 'linux-arm64', 'macos-x64', 'macos-arm64', 'windows-x64', 'windows-arm64'];
const versionPattern = /^\d+\.\d+\.\d+(?:-[a-zA-Z0-9.-]+)?(?:\+[a-zA-Z0-9.-]+)?$/;
const seconds = start => Math.round((performance.now() - start) / 10) / 100;
const inside = (root, path) => path === root || path.startsWith(root + sep);
const ordinaryDirectory = path => lstatSync(path).isDirectory() && !lstatSync(path).isSymbolicLink();

function installedRoot(root, kind, version, platform) {
  assert.ok(ordinaryDirectory(root), 'Toolchain root must be an ordinary directory');
  assert.equal(readFileSync(join(root, '.hutch-toolchain'), 'utf8').trim(), version, 'Incomplete toolchain install');
  const suffix = platform.startsWith('windows-') ? '.exe' : '';
  const binaries = kind === 'zig' ? [`zig${suffix}`]
    : kind === 'rust' ? [`bin/rustc${suffix}`, `bin/cargo${suffix}`] : [`bin/go${suffix}`];
  for (const binary of binaries) assert.ok(lstatSync(join(root, binary)).isFile(), `Missing compiler ${binary}`);
}

// Only the exact GitHub cache hit enters the otherwise fresh acceptance home.
// Preserve Hutch's version layout so a different SDK pin still installs normally.
export function stageManagedZig(source, home, platform) {
  assert.ok(platforms.includes(platform));
  const version = readFileSync(join(source, '.hutch-toolchain'), 'utf8').trim();
  assert.match(version, versionPattern);
  const suffix = join('toolchains', 'zig', version, platform);
  assert.ok(source.endsWith(sep + suffix), 'Unexpected Zig cache path');
  installedRoot(source, 'zig', version, platform);
  const target = join(home, suffix);
  const staging = target + '.' + randomUUID();
  try {
    copyToolchain(source, staging);
    installedRoot(staging, 'zig', version, platform);
    renameSync(staging, target);
  } finally { rmSync(staging, { recursive: true, force: true }); }
}

// Hash complete installed inputs, including internal symlinks and file modes.
// A corrupt/incomplete snapshot falls back to Hutch's normal download path.
export function fingerprintToolchain(root) {
  const base = realpathSync(root), hash = createHash('sha256');
  const buffer = Buffer.allocUnsafe(1024 * 1024);
  let files = 0, bytes = 0;
  function visit(directory) {
    for (const name of readdirSync(directory).sort()) {
      const path = join(directory, name), stat = lstatSync(path);
      const key = relative(root, path).split(sep).join('/');
      if (stat.isSymbolicLink()) {
        const target = readlinkSync(path);
        assert.ok(!isAbsolute(target) && inside(base, realpathSync(path)), `Toolchain link escapes snapshot: ${key}`);
        hash.update(JSON.stringify(['link', key, target]) + '\n');
      } else if (stat.isDirectory()) {
        hash.update(JSON.stringify(['directory', key]) + '\n');
        visit(path);
      } else {
        assert.ok(stat.isFile(), `Unsupported toolchain entry: ${key}`);
        const content = createHash('sha256'), fd = openSync(path, 'r');
        try {
          let length;
          while ((length = readSync(fd, buffer, 0, buffer.length, null)) > 0) content.update(buffer.subarray(0, length));
        } finally { closeSync(fd); }
        hash.update(JSON.stringify(['file', key, stat.size, stat.mode & 0o777, content.digest('hex')]) + '\n');
        files++; bytes += stat.size;
      }
    }
  }
  visit(root);
  return { sha256: hash.digest('hex'), files, bytes };
}

// Native directory copies avoid Node's per-file overhead for Rust's large
// distribution. Clone when supported; every destination remains independent.
export function copyToolchain(source, destination) {
  assert.ok(!existsSync(destination), 'Toolchain copy destination must be fresh');
  mkdirSync(dirname(destination), { recursive: true });
  let result;
  const invoke = (command, args) => spawnSync(command, args, { encoding: 'utf8', timeout: 300_000, maxBuffer: 1024 * 1024, windowsHide: true });
  if (process.platform === 'win32') {
    result = invoke(join(process.env.SystemRoot || 'C:\\Windows', 'System32', 'robocopy.exe'),
      [source, destination, '/E', '/COPY:DAT', '/DCOPY:DAT', '/SL', '/R:1', '/W:1', '/MT:16', '/NFL', '/NDL', '/NJH', '/NJS', '/NP']);
    if (!result.error && result.status >= 0 && result.status < 8) return;
  } else if (process.platform === 'darwin') {
    result = invoke('/bin/cp', ['-cRp', source, destination]);
    if (!result.error && result.status === 0) return;
    // Namespace's volume and ordinary Hutch home may use different devices.
    rmSync(destination, { recursive: true, force: true });
    result = invoke('/bin/cp', ['-Rp', source, destination]);
  } else {
    result = invoke('cp', ['-a', '--reflink=auto', source, destination]);
  }
  assert.ok(!result.error && result.status === 0,
    `Toolchain copy failed: ${result.error?.message || result.stderr || result.stdout || result.status}`);
}

export function createToolchainCache({ root, platform, hutchVersion, hutchHome, output, env, provenance = {}, log = console.log }) {
  if (!root) return null;
  assert.ok(isAbsolute(root), 'SMOKE_TOOLCHAIN_CACHE must be absolute');
  assert.ok(platforms.includes(platform), 'Invalid toolchain cache platform');
  assert.match(hutchVersion, versionPattern, 'Invalid Hutch cache version');
  const scoped = join(root, `snapshots-v${schema}`, hutchVersion, platform);
  mkdirSync(scoped, { recursive: true });
  const restored = new Set();
  const report = { schema, hutchVersion, platform, provenance, previous: null, restore: [], save: [], compilerCaches: {} };
  const reportPath = join(output, 'toolchain-cache.json');
  const previousPath = join(scoped, 'previous-run.json');
  try { report.previous = JSON.parse(readFileSync(previousPath, 'utf8')); } catch { /* Cold volume. */ }
  const record = () => writeFileSync(reportPath, JSON.stringify(report, null, 2) + '\n');
  const warn = (phase, kind, version, error) => {
    log(`[desktop-smoke cache] ${phase} ${kind}/${version}: ${error.message}; using ordinary Hutch installation`);
  };
  const compilerEnvironment = {};
  // Hutch clears ZIG_* overrides, but Zig honors XDG_CACHE_HOME on POSIX.
  // Keep Windows identity variables (including LOCALAPPDATA) unchanged.
  if (process.platform !== 'win32') {
    const freshXdg = join(dirname(hutchHome), 'xdg-cache');
    const zig = join(root, 'compiler-v1', platform, 'zig');
    mkdirSync(freshXdg, { recursive: true });
    mkdirSync(zig, { recursive: true });
    symlinkSync(zig, join(freshXdg, 'zig'), 'dir');
    compilerEnvironment.XDG_CACHE_HOME = freshXdg;
    report.compilerCaches.zig = zig;
  }
  compilerEnvironment.GOCACHE = join(root, 'compiler-v1', platform, 'go');
  mkdirSync(compilerEnvironment.GOCACHE, { recursive: true });
  report.compilerCaches.go = compilerEnvironment.GOCACHE;
  log(`[desktop-smoke cache] predecessor ${report.previous ? JSON.stringify(report.previous) : 'none (cold volume)'}`);
  record();
  // If a cache directory/report cannot be initialized, the caller can fall
  // back without leaving its child processes pointed at a broken cache.
  Object.assign(env, compilerEnvironment);
  return {
    report,
    restore() {
      const started = performance.now();
      for (const kind of kinds) {
        const family = join(scoped, kind);
        if (!existsSync(family)) continue;
        if (!ordinaryDirectory(family)) {
          report.restore.push({ kind, status: 'miss', reason: 'Toolchain cache family must be an ordinary directory' });
          continue;
        }
        for (const version of readdirSync(family).filter(name => versionPattern.test(name)).sort()) {
          const item = { kind, version, status: 'miss' }, start = performance.now();
          const snapshot = join(family, version), payload = join(snapshot, 'payload');
          const destination = join(hutchHome, 'toolchains', kind, version, platform);
          if (existsSync(destination)) {
            report.restore.push({ kind, version, status: 'miss', reason: 'Preserved existing toolchain directory' });
            continue;
          }
          try {
            assert.ok(ordinaryDirectory(snapshot), 'Snapshot must be an ordinary directory');
            const manifest = JSON.parse(readFileSync(join(snapshot, 'complete.json'), 'utf8'));
            assert.deepEqual([manifest.schema, manifest.hutchVersion, manifest.platform, manifest.kind, manifest.version],
              [schema, hutchVersion, platform, kind, version], 'Snapshot identity mismatch');
            installedRoot(payload, kind, version, platform);
            const verificationStart = performance.now();
            assert.deepEqual(fingerprintToolchain(payload), manifest.fingerprint, 'Snapshot content changed');
            item.verificationSeconds = seconds(verificationStart);
            const copyStart = performance.now();
            copyToolchain(payload, destination);
            item.copySeconds = seconds(copyStart);
            item.status = 'hit'; item.origin = manifest.provenance; item.bytes = manifest.fingerprint.bytes;
            restored.add(`${kind}/${version}`);
          } catch (error) {
            item.reason = error.message;
            rmSync(destination, { recursive: true, force: true });
            warn('restore', kind, version, error);
          }
          item.seconds = seconds(start); report.restore.push(item);
          log(`[desktop-smoke cache] restore ${kind}/${version}: ${item.status}, ${item.seconds}s`);
        }
      }
      report.restoreSeconds = seconds(started); record();
    },
    save() {
      const started = performance.now();
      for (const kind of kinds) {
        const family = join(hutchHome, 'toolchains', kind);
        if (!existsSync(family)) continue;
        if (!ordinaryDirectory(family)) {
          report.save.push({ kind, status: 'miss', reason: 'Installed toolchain family must be an ordinary directory' });
          continue;
        }
        for (const version of readdirSync(family).filter(name => versionPattern.test(name)).sort()) {
          if (restored.has(`${kind}/${version}`)) continue; // Never re-hash/copy an unchanged restored snapshot.
          const source = join(family, version, platform);
          if (!existsSync(source)) continue;
          const item = { kind, version, status: 'miss' }, start = performance.now();
          const destination = join(scoped, kind, version);
          const temporary = `${destination}.pending-${randomUUID()}`;
          try {
            installedRoot(source, kind, version, platform);
            const verificationStart = performance.now();
            const fingerprint = fingerprintToolchain(source);
            item.verificationSeconds = seconds(verificationStart);
            const copyStart = performance.now();
            copyToolchain(source, join(temporary, 'payload'));
            item.copySeconds = seconds(copyStart);
            writeFileSync(join(temporary, 'complete.json'), JSON.stringify({ schema, hutchVersion, platform, kind, version, fingerprint, provenance }) + '\n');
            rmSync(destination, { recursive: true, force: true });
            renameSync(temporary, destination);
            item.status = 'saved'; item.bytes = fingerprint.bytes;
          } catch (error) { item.reason = error.message; warn('save', kind, version, error); }
          finally { rmSync(temporary, { recursive: true, force: true }); }
          item.seconds = seconds(start); report.save.push(item);
          log(`[desktop-smoke cache] save ${kind}/${version}: ${item.status}, ${item.seconds}s`);
        }
      }
      report.saveSeconds = seconds(started);
      writeFileSync(previousPath, JSON.stringify(provenance) + '\n');
      record();
    },
  };
}
