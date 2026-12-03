import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { setTimeout as delay } from 'node:timers/promises';

const argumentsMap = new Map(process.argv.slice(2).map(value => {
  const index = value.indexOf('=');
  return index < 0 ? [value, true] : [value.slice(0, index), value.slice(index + 1)];
}));
const guardKind = argumentsMap.get('--guard');
assert(['none', 'caffeinate'].includes(guardKind), 'Expected --guard=none or caffeinate');
const idleSeconds = Number(argumentsMap.get('--idle-seconds') ?? 700);
assert(Number.isInteger(idleSeconds) && idleSeconds >= 700 && idleSeconds <= 1200);
assert.equal(process.platform, 'darwin', 'This diagnostic requires macOS');
const compileOnly = argumentsMap.get('--compile-only') === true;
assert(compileOnly || process.env.CI === 'true', 'Desktop execution is restricted to CI');
assert(argumentsMap.get('--output-dir'), 'Expected --output-dir');
const output = resolve(argumentsMap.get('--output-dir'));
const scriptDirectory = dirname(fileURLToPath(import.meta.url));
const repository = resolve(scriptDirectory, '../..');
const helper = join(output, 'idle-session-state');
mkdirSync(output, { recursive: true });
const report = { guardKind, idleSeconds, startedAt: new Date().toISOString(),
  sourceRevision: spawnSync('git', ['rev-parse', 'HEAD'], { cwd: repository, encoding: 'utf8' }).stdout?.trim(),
  tests: [], snapshots: [], configurations: [], guard: null };
let guard;
let guardExit;
let interrupted;
const controller = new AbortController();
const save = () => writeFileSync(join(output, 'report.json'), JSON.stringify(report, null, 2) + '\n');
const onSignal = signal => {
  interrupted = signal;
  controller.abort();
};
const onInt = () => onSignal('SIGINT');
const onTerm = () => onSignal('SIGTERM');
process.on('SIGINT', onInt);
process.on('SIGTERM', onTerm);

function command(name, executable, args, timeout = 10_000) {
  const started = performance.now();
  const result = spawnSync(executable, args, {
    cwd: repository, encoding: 'utf8', timeout, maxBuffer: 8 * 1024 * 1024,
  });
  writeFileSync(join(output, `${name}.stdout.log`), result.stdout ?? '');
  writeFileSync(join(output, `${name}.stderr.log`), result.stderr ?? '');
  return { command: [executable, ...args], exitCode: result.status, signal: result.signal,
    error: result.error ? String(result.error) : null,
    elapsedSeconds: (performance.now() - started) / 1000,
    stdout: result.stdout ?? '', stderr: result.stderr ?? '' };
}

function guardState() {
  let alive = false;
  if (guard?.pid) {
    try { process.kill(guard.pid, 0); alive = true; } catch {}
  }
  return { pid: guard?.pid ?? null, alive,
    exitCode: guard?.exitCode ?? null, signal: guard?.signalCode ?? null };
}

function snapshot(label) {
  const result = command(`${label}-session`, helper, []);
  let state = null;
  try { state = JSON.parse(result.stdout); } catch {}
  const entry = { label, observedAt: new Date().toISOString(),
    exitCode: result.exitCode, error: result.error, state, guard: guardState() };
  report.snapshots.push(entry);
  console.log(JSON.stringify(entry));
  save();
}

function configuration(label) {
  const power = command(`${label}-pmset-custom`, '/usr/bin/pmset', ['-g', 'custom']);
  const assertions = command(`${label}-pmset-assertions`, '/usr/bin/pmset', ['-g', 'assertions']);
  const preferences = [];
  for (const scope of ['user', 'currentHost']) {
    for (const key of ['idleTime', 'askForPassword', 'askForPasswordDelay']) {
      const args = [...(scope === 'currentHost' ? ['-currentHost'] : []),
        'read', 'com.apple.screensaver', key];
      const result = spawnSync('/usr/bin/defaults', args,
        { encoding: 'utf8', timeout: 10_000, maxBuffer: 4096 });
      preferences.push({ scope, key, exitCode: result.status,
        value: result.status === 0 ? result.stdout.trim().slice(0, 256) : null });
    }
  }
  let processRecord = null;
  if (guard?.pid) {
    const result = command(`${label}-caffeinate-process`, '/bin/ps',
      ['-p', String(guard.pid), '-o', 'pid=,ppid=,comm=']);
    processRecord = { exitCode: result.exitCode, output: result.stdout.trim() };
  }
  report.configurations.push({ label, observedAt: new Date().toISOString(),
    powerExitCode: power.exitCode, assertionsExitCode: assertions.exitCode,
    preferences, guard: guardState(), processRecord });
  save();
}

function fixtures(phase) {
  for (const name of ['test-macos-window-input.mjs', 'test-macos-shortcut-delivery.sh']) {
    if (interrupted) throw new Error(`Interrupted by ${interrupted}`);
    const path = join(repository, 'package/scripts', name);
    const executable = name.endsWith('.mjs') ? process.execPath : '/bin/bash';
    const result = command(`${phase}-${name}`, executable, [path], 180_000);
    const entry = { phase, name, sourceSha256: createHash('sha256').update(readFileSync(path)).digest('hex'),
      exitCode: result.exitCode, signal: result.signal, error: result.error,
      elapsedSeconds: result.elapsedSeconds, skipped: /\bSKIP:/.test(result.stdout) };
    report.tests.push(entry);
    process.stdout.write(result.stdout);
    process.stderr.write(result.stderr);
    console.log(JSON.stringify(entry));
    save();
  }
}

try {
  if (guardKind === 'caffeinate' && !compileOnly) {
    // Exactly one owned assertion process. Never change credentials, lock policy,
    // defaults, pmset configuration, or other jobs' assertions.
    const guardArguments = ['-d', '-i', '-u', '-t', '1800', '-w', String(process.pid)];
    guard = spawn('/usr/bin/caffeinate', guardArguments, { stdio: 'ignore' });
    guardExit = new Promise(resolve => {
      guard.once('error', error => resolve({ error: String(error) }));
      guard.once('exit', (exitCode, signal) => resolve({ exitCode, signal }));
    });
    report.guard = { command: ['/usr/bin/caffeinate', ...guardArguments], pid: guard.pid };
  }
  const compiled = command('compile-session-state', 'xcrun',
    ['clang', '-fobjc-arc', '-framework', 'AppKit', '-framework', 'CoreGraphics',
      join(scriptDirectory, 'idle-session-state.m'), '-o', helper], 120_000);
  assert.equal(compiled.exitCode, 0, `Session observer compilation failed: ${compiled.stderr}`);
  if (compileOnly) {
    report.status = 'compiled-only';
  } else {
    snapshot('initial');
    configuration('before');
    fixtures('before');
    snapshot('before-idle');
    const idleStarted = performance.now();
    async function waitForIdleSeconds(seconds) {
      const deadline = idleStarted + seconds * 1000;
      while (performance.now() < deadline) {
        await delay(Math.max(1, deadline - performance.now()),
          undefined, { signal: controller.signal });
      }
    }
    report.idleStartedAt = new Date().toISOString();
    save();
    // Observe without creating windows or posting events. No activation, test,
    // screenshot, or user-input command runs during the inactivity interval.
    for (let elapsed = 60; elapsed < idleSeconds; elapsed += 60) {
      await waitForIdleSeconds(elapsed);
      snapshot(`idle-${elapsed}s`);
    }
    await waitForIdleSeconds(idleSeconds);
    report.idleElapsedSeconds = (performance.now() - idleStarted) / 1000;
    assert(report.idleElapsedSeconds >= idleSeconds, 'The full inactivity interval must elapse');
    snapshot('after-idle');
    configuration('after-idle');
    const capture = command('after-idle-screenshot', '/usr/sbin/screencapture',
      ['-x', join(output, 'after-idle.png')], 8000);
    report.screenshot = { exitCode: capture.exitCode, error: capture.error };
    fixtures('after');
    snapshot('after-tests');
    report.status = report.tests.every(test => test.exitCode === 0 && !test.skipped) &&
      report.snapshots.every(entry => entry.exitCode === 0 && entry.state &&
        (guardKind === 'none' || entry.guard.alive)) ? 'passed' : 'failed';
    if (report.status !== 'passed') process.exitCode = 1;
  }
} catch (error) {
  report.status = 'failed';
  report.error = String(error.stack ?? error);
  process.exitCode = interrupted === 'SIGINT' ? 130 : interrupted === 'SIGTERM' ? 143 : 1;
} finally {
  if (guard?.pid) {
    report.guardBeforeCleanup = guardState();
    guard.kill('SIGTERM');
    report.guardCleanup = await Promise.race([guardExit, delay(5000).then(() => null)]);
    if (!report.guardCleanup && guardState().alive) {
      guard.kill('SIGKILL');
      report.guardCleanup = await Promise.race([guardExit, delay(1000).then(() => ({ error: 'Guard did not exit' }))]);
    }
  }
  report.finishedAt = new Date().toISOString();
  save();
  process.off('SIGINT', onInt);
  process.off('SIGTERM', onTerm);
  console.log(JSON.stringify({ status: report.status, guardKind, tests: report.tests,
    idleElapsedSeconds: report.idleElapsedSeconds, report: join(output, 'report.json') }));
}
