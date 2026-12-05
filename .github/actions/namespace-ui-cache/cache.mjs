import * as fs from 'node:fs';
import { spawnSync } from 'node:child_process';
import { join, resolve } from 'node:path';
import { performance } from 'node:perf_hooks';
import { fileURLToPath } from 'node:url';

const markerName = 'electrobun-ui-cache-provenance.json';

export function cachePaths(workspace) {
  const root = resolve(workspace);
  const project = join(root, 'package', 'src', 'ui-core');
  return {
    root,
    project,
    global: join(root, '.namespace-ui-cache', 'zig-global'),
    local: join(project, '.zig-cache', 'compiler'),
    runtime: join(project, '.zig-cache', 'tmp'),
  };
}

function ordinaryDirectory(path) {
  fs.mkdirSync(path, { recursive: true });
  const info = fs.lstatSync(path);
  if (!info.isDirectory() || info.isSymbolicLink()) {
    throw new Error(`UI runtime directory must be an ordinary directory: ${path}`);
  }
}

export function initializePaths(workspace) {
  const paths = cachePaths(workspace);
  ordinaryDirectory(join(paths.project, '.zig-cache'));
  ordinaryDirectory(paths.runtime);
  if (fs.readdirSync(paths.runtime).length !== 0) {
    throw new Error('UI runtime scratch must start empty');
  }
  // Namespace creates the final mounts. Retain ordinary parents for runtime
  // scratch, which Zig's std.testing.tmpDir opens directly beneath .zig-cache.
  ordinaryDirectory(join(paths.root, '.namespace-ui-cache'));
  return paths;
}

function appendEnvironment(path, values) {
  if (!path) throw new Error('GitHub Actions output file is missing');
  fs.appendFileSync(path, Object.entries(values).map(([key, value]) => {
    if (/[\r\n]/.test(value)) throw new Error(`Invalid multiline ${key}`);
    return `${key}=${value}\n`;
  }).join(''));
}

function runChecked(command, args, cwd) {
  const result = spawnSync(command, args, { cwd, encoding: 'utf8' });
  if (result.error) throw result.error;
  if (result.status !== 0) throw new Error(`${command} ${args.join(' ')} failed: ${result.stderr}`);
  return result.stdout.trim();
}

export function readProvenance(directory) {
  const path = join(directory, markerName);
  try {
    const stat = fs.lstatSync(path);
    if (!stat.isFile() || stat.isSymbolicLink() || stat.size > 16384) return null;
    const data = JSON.parse(fs.readFileSync(path, 'utf8'));
    if (data.schema !== 1 || data.status !== 'success' ||
        !['ref', 'sha', 'runId', 'runAttempt', 'zigVersion', 'platform', 'arch', 'completedAt']
          .every((key) => typeof data[key] === 'string')) return null;
    return data;
  } catch (error) {
    if (error.code === 'ENOENT' || error instanceof SyntaxError) return null;
    throw error;
  }
}

export function inspectCache(directory) {
  // A provenance hit identifies a previous successful job, while object counts
  // show what actually survived the volume fork. Neither skips compilation.
  const entries = fs.readdirSync(directory);
  let objectDirectories = 0;
  try { objectDirectories = fs.readdirSync(join(directory, 'o')).length; }
  catch (error) { if (error.code !== 'ENOENT') throw error; }
  const original = join(directory, `.write-probe-${process.pid}`);
  const renamed = `${original}.renamed`;
  try {
    fs.writeFileSync(original, 'ui-cache', { flag: 'wx' });
    fs.renameSync(original, renamed);
    if (fs.readFileSync(renamed, 'utf8') !== 'ui-cache') throw new Error('UI cache access probe failed');
  } finally {
    fs.rmSync(original, { force: true });
    fs.rmSync(renamed, { force: true });
  }
  return { previous: readProvenance(directory), topLevelEntries: entries.length, objectDirectories };
}

export function writeProvenance(directory, data) {
  fs.writeFileSync(join(directory, markerName), `${JSON.stringify(data, null, 2)}\n`);
}

function summary(environment, line) {
  if (environment.GITHUB_STEP_SUMMARY) fs.appendFileSync(environment.GITHUB_STEP_SUMMARY, `${line}\n`);
}

export function runTimed(command, args, { cwd, env = process.env } = {}) {
  const start = performance.now();
  const result = spawnSync(command, args, { cwd, env, stdio: 'inherit' });
  const seconds = Math.round((performance.now() - start) / 10) / 100;
  if (result.error) throw result.error;
  if (result.signal) throw new Error(`${command} terminated by ${result.signal}`);
  return { seconds, exitCode: result.status ?? 1 };
}

export function main(args = process.argv.slice(2), environment = process.env) {
  const [mode, phase] = args;
  const paths = cachePaths(environment.GITHUB_WORKSPACE || process.cwd());
  if (mode === 'run') {
    const commands = {
      test: ['build', 'test', '--summary', 'all'],
      library: ['build', '-Dtools=false', '-Doptimize=ReleaseSmall', '--prefix', 'zig-out-small', '--summary', 'all'],
    };
    if (!Object.hasOwn(commands, phase)) throw new Error(`Unknown UI phase: ${phase}`);
    const timing = runTimed('zig', commands[phase], { cwd: paths.project, env: environment });
    console.log(JSON.stringify({ event: 'ui-core-timing', phase, ...timing }));
    summary(environment, `UI core ${phase}: **${timing.seconds}s** (exit ${timing.exitCode}).`);
    return timing.exitCode;
  }

  if (!environment.RUNNER_NAME?.startsWith('nsc-runner-') || !environment.NSC_CACHE_PATH) {
    throw new Error('UI compiler cache requires a Namespace runner with a cache volume');
  }
  if (mode === 'initialize') {
    initializePaths(paths.root);
    appendEnvironment(environment.GITHUB_OUTPUT, { 'zig-global': paths.global, 'zig-local': paths.local });
    appendEnvironment(environment.GITHUB_ENV, {
      ZIG_GLOBAL_CACHE_DIR: paths.global,
      ZIG_LOCAL_CACHE_DIR: paths.local,
      ELECTROBUN_NAMESPACE_UI_CACHE: '1',
    });
    return 0;
  }
  if (environment.ZIG_GLOBAL_CACHE_DIR !== paths.global || environment.ZIG_LOCAL_CACHE_DIR !== paths.local) {
    throw new Error('Zig cache directories were changed after Namespace UI cache setup');
  }
  if (mode === 'prepare') {
    const global = inspectCache(paths.global);
    const local = inspectCache(paths.local);
    const report = {
      event: 'ui-core-cache', ref: environment.ELECTROBUN_UI_CACHE_REF,
      namespaceMountHit: environment.ELECTROBUN_UI_CACHE_MOUNT_HIT || 'not-reported',
      global, local, zigEnvironment: runChecked('zig', ['env'], paths.project),
    };
    console.log(JSON.stringify(report, null, 2));
    summary(environment, '### UI compiler cache');
    for (const [name, value] of Object.entries({ global, local })) {
      const previous = value.previous;
      summary(environment, `- ${name}: ${value.objectDirectories} object directories; previous successful source: ${previous ? `${previous.ref} (${previous.sha}), run ${previous.runId}/${previous.runAttempt}` : 'none'}.`);
    }
    summary(environment, 'Compiler work is reusable; the test executable runs again on every job.');
    return 0;
  }
  if (mode === 'finish') {
    const provenance = {
      schema: 1, status: 'success', ref: environment.ELECTROBUN_UI_CACHE_REF || environment.GITHUB_REF || '',
      sha: runChecked('git', ['rev-parse', 'HEAD'], paths.root),
      runId: environment.GITHUB_RUN_ID || '', runAttempt: environment.GITHUB_RUN_ATTEMPT || '',
      zigVersion: runChecked('zig', ['version'], paths.project), platform: process.platform, arch: process.arch,
      completedAt: new Date().toISOString(),
    };
    for (const directory of [paths.global, paths.local]) writeProvenance(directory, provenance);
    console.log(JSON.stringify({ event: 'ui-core-cache-completed', ...provenance }));
    return 0;
  }
  throw new Error(`Unknown UI cache mode: ${mode}`);
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  process.exitCode = main();
}
