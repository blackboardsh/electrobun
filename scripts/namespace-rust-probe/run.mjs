import { spawn, spawnSync } from 'node:child_process';
import { appendFileSync, mkdirSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

if (process.platform !== 'win32' || process.env.CI !== 'true') throw new Error('Run this probe only on Windows CI');
const here = dirname(fileURLToPath(import.meta.url));
const root = resolve(here, '../..');
const output = process.env.ELECTROBUN_RUST_PROBE_OUTPUT;
const mode = process.env.ELECTROBUN_RUST_PROBE_MODE;
if (!output || !['namespace-system', 'namespace-interactive', 'github-direct'].includes(mode)) throw new Error('Missing probe output/mode');
mkdirSync(output, { recursive: true });
const powershell = process.env.ELECTROBUN_RUST_PROBE_PWSH;
if (!powershell) throw new Error('Expected absolute Actions PowerShell executable');
const flags = ['-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File'];
const started = Date.now();
const report = { mode, variant: process.env.ELECTROBUN_RUST_PROBE_VARIANT, startedAt: new Date().toISOString(), deadlineSeconds: 720, status: 'running' };
const save = () => writeFileSync(join(output, 'report.json'), JSON.stringify(report, null, 2));
save();
function sample(hostDetails = false) {
  const result = spawnSync(powershell, [...flags, join(here, 'sample.ps1'), ...(hostDetails ? ['-HostDetails'] : [])], {
    encoding: 'utf8', timeout: hostDetails ? 30000 : 12000, maxBuffer: 1024 * 1024,
  });
  try {
    const data = JSON.parse(result.stdout.trim());
    appendFileSync(join(output, 'process-samples.ndjson'), JSON.stringify(data) + '\n');
    if (hostDetails) console.log(JSON.stringify(data.host));
  } catch {
    appendFileSync(join(output, 'process-samples.ndjson'), JSON.stringify({ timestamp: new Date().toISOString(), samplingFailed: true, status: result.status, signal: result.signal, errorCode: result.error?.code }) + '\n');
  }
}
sample(true);
const commandFile = join(here, 'run-rust.ps1');
const commandArgs = mode !== 'namespace-interactive'
  ? [...flags, commandFile]
  : [...flags, join(root, 'scripts/namespace-windows/invoke-interactive.ps1'), '-CommandFile', commandFile,
    '-WorkingDirectory', join(root, 'package'), '-TimeoutSeconds', '660', '-DiagnosticsDirectory', join(output, 'bridge')];
const child = spawn(powershell, commandArgs, { cwd: join(root, 'package'), stdio: ['ignore', 'pipe', 'pipe'], env: {
  ...process.env, ELECTROBUN_RUST_PHASE_LOG: join(output, 'phases.ndjson'),
} });
report.childPid = child.pid;
save();
for (const [name, stream, destination] of [['stdout', child.stdout, process.stdout], ['stderr', child.stderr, process.stderr]]) {
  stream.on('data', chunk => {
    appendFileSync(join(output, `${name}.log`), chunk);
    destination.write(chunk);
  });
}
// A separate process observes synchronous tar, Rust, and cpSync operations.
const sampler = setInterval(() => sample(), 20000);
let timedOut = false;
const timeout = setTimeout(() => {
  timedOut = true;
  report.status = 'timed-out';
  save();
  sample();
  // Only this probe's process tree; bridge also contains its interactive child
  // in a kill-on-close Job Object and has its own earlier 660-second deadline.
  const killed = spawnSync(join(process.env.SystemRoot, 'System32/taskkill.exe'), ['/PID', String(child.pid), '/T', '/F'], { timeout: 10000, encoding: 'utf8' });
  report.timeoutCleanupStatus = killed.status;
  save();
}, Math.max(1, 720000 - (Date.now() - started)));
const result = await new Promise(resolveResult => {
  child.once('error', error => resolveResult({ exitCode: 125, errorCode: error.code }));
  child.once('close', (exitCode, signal) => resolveResult({ exitCode, signal }));
});
clearInterval(sampler);
clearTimeout(timeout);
sample();
Object.assign(report, result, { status: timedOut ? 'timed-out' : result.exitCode === 0 ? 'passed' : 'failed', finishedAt: new Date().toISOString(), elapsedSeconds: (Date.now() - started) / 1000 });
save();
process.exitCode = timedOut ? 124 : (result.exitCode ?? 125);
