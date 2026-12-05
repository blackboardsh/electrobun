import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { accessSync, appendFileSync, constants, existsSync, mkdtempSync, readdirSync, realpathSync, unlinkSync } from 'node:fs';
import { delimiter, dirname, isAbsolute, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const describePython = 'import json,sys; print(json.dumps({"executable":sys.executable,"prefix":sys.prefix,"basePrefix":sys.base_prefix,"version":list(sys.version_info[:3])}))';

function githubEnvironment(name, value) {
  assert(process.env.GITHUB_ENV, 'GITHUB_ENV is required');
  assert(!/[\r\n]/.test(value), `${name} must be one line`);
  appendFileSync(process.env.GITHUB_ENV, `${name}=${value}\n`);
}

function run(executable, args, { capture = false, env = process.env } = {}) {
  const result = spawnSync(executable, args, {
    env, encoding: 'utf8', timeout: 600_000,
    stdio: capture ? ['ignore', 'pipe', 'inherit'] : 'inherit',
  });
  if (result.error) throw result.error;
  assert.equal(result.status, 0, `${executable} ${args.join(' ')} failed (${result.signal || result.status})`);
  return capture ? result.stdout : undefined;
}

export function validateVersion(details) {
  assert.deepEqual(details.version.slice(0, 2), [3, 12], 'Desktop tests require Python 3.12');
  assert(isAbsolute(details.executable), 'Python must report its absolute executable');
}

export function validateVirtualEnvironment(details, directory, executable) {
  validateVersion(details);
  const normalized = (path) => process.platform === 'win32' ? resolve(path).toLowerCase() : resolve(path);
  assert.equal(normalized(details.prefix), normalized(directory), 'Python must use the job virtual environment');
  assert.notEqual(normalized(details.basePrefix), normalized(directory), 'Python must not install into its base interpreter');
  assert.equal(normalized(details.executable), normalized(executable), 'Python must execute from the job virtual environment');
}

export function repairMacPythonCache(root, architecture) {
  const inspected = [];
  if (!existsSync(root)) return inspected;
  for (const version of readdirSync(root)) {
    if (!/^3\.12\.\d+$/.test(version)) continue;
    const installation = join(root, version, architecture);
    const marker = `${installation}.complete`;
    if (!existsSync(marker)) continue;
    const executable = join(installation, 'bin', 'python');
    const details = { version, architecture, executable, invalidated: false };
    try {
      accessSync(executable, constants.X_OK);
      details.realExecutable = realpathSync(executable);
      const probe = spawnSync(executable, ['--version'], {
        encoding: 'utf8', timeout: 10_000, maxBuffer: 4096,
      });
      details.probe = { status: probe.status, signal: probe.signal,
        version: (probe.stdout || probe.stderr || '').trim(), error: probe.error?.code };
      if (probe.error) throw probe.error;
      assert.equal(probe.status, 0, 'Cached Python cannot execute');
      assert.match(details.probe.version, /^Python 3\.12\./, 'Cached Python version does not match its cache entry');
    } catch (error) {
      // Remove only the validity marker. setup-python will run its normal
      // installer to recreate the framework and its toolcache links.
      unlinkSync(marker);
      details.invalidated = true;
      details.reason = error.code || String(error);
    }
    inspected.push(details);
  }
  return inspected;
}

function prepareToolcache() {
  assert.equal(process.platform, 'darwin', 'This cache repair is specific to macOS');
  // setup-python v6 forces this root on macOS even when its toolcache environment
  // variables are overridden. Its installer caches links into /Library/Frameworks,
  // whose targets may be absent on a fresh VM restoring the same cache volume.
  const root = '/Users/runner/hostedtoolcache/Python';
  console.log(JSON.stringify({ pythonToolcache: root,
    inspected: repairMacPythonCache(root, process.arch) }));
}

function requiredTemporaryDirectory() {
  assert(process.env.RUNNER_TEMP && isAbsolute(process.env.RUNNER_TEMP), 'An absolute RUNNER_TEMP is required');
  return process.env.RUNNER_TEMP;
}

function install() {
  const basePython = process.env.DESKTOP_BASE_PYTHON;
  assert(basePython && isAbsolute(basePython), 'DESKTOP_BASE_PYTHON must be setup-python\'s absolute python-path output');
  const base = JSON.parse(run(basePython, ['-c', describePython], { capture: true }));
  validateVersion(base);
  console.log(`Base Python: ${JSON.stringify(base)}`);
  const environment = mkdtempSync(join(requiredTemporaryDirectory(), 'desktop-python-venv-'));
  run(basePython, ['-m', 'venv', environment]);
  const executable = join(environment, process.platform === 'win32' ? 'Scripts/python.exe' : 'bin/python');
  const details = JSON.parse(run(executable, ['-c', describePython], { capture: true }));
  validateVirtualEnvironment(details, environment, executable);
  console.log(`Desktop Python: ${JSON.stringify(details)}`);
  const bin = dirname(executable);
  const childEnvironment = { ...process.env, VIRTUAL_ENV: environment,
    PATH: `${bin}${delimiter}${process.env.PATH || ''}` };
  // Verify the plain command used by later steps and their subprocesses, too.
  const fromPath = JSON.parse(run('python', ['-c', describePython], { capture: true, env: childEnvironment }));
  validateVirtualEnvironment(fromPath, environment, executable);
  const requirements = fileURLToPath(new URL('requirements.txt', import.meta.url));
  run(executable, ['-m', 'pip', 'install', '--disable-pip-version-check', '-r', requirements], { env: childEnvironment });
  assert(process.env.GITHUB_PATH, 'GITHUB_PATH is required');
  assert(!/[\r\n]/.test(bin), 'Python bin directory must be one line');
  appendFileSync(process.env.GITHUB_PATH, `${bin}\n`);
  githubEnvironment('VIRTUAL_ENV', environment);
  githubEnvironment('SMOKE_PYTHON', executable);
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const command = process.argv[2];
  assert.equal(process.argv.length, 3, 'Expected prepare-toolcache or install');
  if (command === 'prepare-toolcache') prepareToolcache();
  else if (command === 'install') install();
  else throw new Error(`Unknown command: ${command}`);
}
