import assert from 'node:assert/strict';
import { spawn, execFile } from 'node:child_process';
import { createHash } from 'node:crypto';
import { appendFileSync, existsSync, mkdirSync, readFileSync, unlinkSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { promisify } from 'node:util';
import { fileURLToPath } from 'node:url';

const exec = promisify(execFile);
assert.equal(process.platform, 'win32');
assert.equal(process.arch, 'x64');
const packageRoot = process.cwd();
const root = resolve(packageRoot, '..');
const kitchen = join(root, 'kitchen');
const harness = dirname(fileURLToPath(import.meta.url));
const output = process.env.ELECTROBUN_FOCUSED_OUTPUT;
assert.ok(output);
mkdirSync(output, { recursive: true });
const variant = process.env.ELECTROBUN_FOCUSED_VARIANT;
assert.ok(['namespace-baseline', 'namespace-web-security', 'github-baseline', 'namespace-runtime-update'].includes(variant));
const removeBrowserFlag = variant === 'namespace-web-security';
const candidate = removeBrowserFlag || variant === 'namespace-runtime-update';
const hash = value => createHash('sha256').update(value).digest('hex');
const report = { variant, startedAt: new Date().toISOString(), sourceRevision: 'cd50881f9e9d31760ccdce9a44c99ebff85c14e9', stages: [], runtimeProcesses: [] };
if (variant === 'namespace-runtime-update') {
  report.runtimeInstall = JSON.parse(readFileSync(join(output, 'runtime-install.json'), 'utf8'));
  assert.match(report.runtimeInstall.expectedVersion, /^\d+\.\d+\.\d+\.\d+$/);
  assert.equal(report.runtimeInstall.installedVersion, report.runtimeInstall.expectedVersion);
}
const save = () => writeFileSync(join(output, 'report.json'), JSON.stringify(report, null, 2));
let sampling;
let activeStage = 'initial';
let activeChildPid = 0;
const seen = new Set();
async function sample() {
  if (sampling) return sampling;
  const stage = activeStage;
  const rootProcessId = activeChildPid;
  sampling = (async () => {
    try {
      const result = await exec('pwsh', ['-NoLogo', '-NoProfile', '-File', join(harness, 'runtime-sample.ps1'), '-RootProcessId', String(rootProcessId)], { timeout: 10_000, maxBuffer: 2 * 1024 * 1024, windowsHide: true });
      const row = { stage, ...JSON.parse(result.stdout) };
      appendFileSync(join(output, 'webview2-runtime.ndjson'), JSON.stringify(row) + '\n');
      for (const item of row.processes ?? []) {
        const key = JSON.stringify(item);
        if (!seen.has(key)) {
          seen.add(key);
          report.runtimeProcesses.push({ stage, rootProcessId, ...item });
          console.log('WEBVIEW2_RUNTIME ' + JSON.stringify({ stage, rootProcessId, ...item }));
        }
      }
    } catch (error) {
      appendFileSync(join(output, 'webview2-runtime.ndjson'), JSON.stringify({ stage, rootProcessId, timestamp: new Date().toISOString(), status: 'sample-error', code: error.code ?? null }) + '\n');
    }
  })().finally(() => { sampling = undefined; });
  return sampling;
}

async function run(label, executable, args, { cwd = packageRoot, env = {}, timeout = 1200, required = true } = {}) {
  activeStage = label;
  const row = { label, required, startedAt: new Date().toISOString(), status: 'running' };
  if (label.startsWith('identity-') || label === 'build-two-native-variants' || label === 'full-windows-uninstaller') row.identitySourceSha256 = hash(readFileSync(identityFile));
  report.stages.push(row);
  save();
  console.log(`FOCUSED_STAGE ${JSON.stringify(row)}`);
  const log = join(output, `${String(report.stages.length).padStart(2, '0')}-${label}.log`);
  const start = Date.now();
  let timer;
  let timeoutCleanup;
  try {
    const child = spawn(executable, args, { cwd, env: { ...process.env, ...env }, stdio: ['ignore', 'pipe', 'pipe'], windowsHide: true });
    activeChildPid = child.pid ?? 0;
    row.childPid = child.pid ?? null;
    for (const stream of ['stdout', 'stderr']) child[stream].on('data', chunk => { appendFileSync(log, chunk); process[stream].write(chunk); });
    const completion = new Promise((resolveResult, reject) => {
      child.once('error', reject);
      child.once('close', (code, signal) => resolveResult({ code, signal }));
    });
    const deadline = new Promise(resolveDeadline => {
      timer = setTimeout(() => {
        row.timedOut = true;
        timeoutCleanup = (async () => {
          try {
            await exec('taskkill', ['/PID', String(child.pid), '/T', '/F'], { timeout: 10_000, windowsHide: true });
            row.timeoutContainment = 'taskkill-tree-succeeded';
          } catch { row.timeoutContainment = 'taskkill-tree-unconfirmed'; }
          child.stdout.destroy();
          child.stderr.destroy();
          child.unref();
          resolveDeadline({ code: null, signal: 'TIMEOUT' });
        })();
      }, timeout * 1000);
    });
    const result = await Promise.race([completion, deadline]);
    if (timeoutCleanup) await timeoutCleanup;
    Object.assign(row, result, { status: result.code === 0 && !row.timedOut ? 'passed' : 'failed' });
  } catch (error) {
    Object.assign(row, { status: 'failed', error: error.message });
  } finally {
    clearTimeout(timer);
    activeChildPid = 0;
    row.finishedAt = new Date().toISOString();
    row.elapsedSeconds = (Date.now() - start) / 1000;
    save();
    console.log(`FOCUSED_STAGE ${JSON.stringify(row)}`);
  }
  // Do not run another GUI phase if a timed-out process tree could still exist.
  // Namespace's original bridge additionally owns the full workload in its Job.
  if (row.timedOut) throw new Error(`Aborting diagnostic after ${label} exceeded its deadline (${row.timeoutContainment})`);
  return row.status === 'passed';
}

const identityFile = join(packageRoot, 'src/launcher/windows_process_identity.zig');
const originalIdentity = readFileSync(identityFile);
const preciseIdentity = readFileSync(join(harness, 'windows-process-identity-precise.zig'));
const wrapperFile = join(packageRoot, 'src/native/win/nativeWrapper.cpp');
const originalWrapper = readFileSync(wrapperFile, 'utf8');
const testIndexFile = join(kitchen, 'src/tests/index.ts');
const originalTestIndex = readFileSync(testIndexFile, 'utf8');
const remoteFixtureFile = join(kitchen, 'src/tests/namespace-appdata-cors-probe.ts');
const remoteFixture = readFileSync(resolve(harness, '../../kitchen/src/tests/namespace-appdata-cors-probe.ts'));
assert.equal(existsSync(remoteFixtureFile), false);
assert.equal(originalTestIndex.split('import { appDataProtocolTests } from "./appdata-protocol.test";').length, 2);
assert.equal(originalTestIndex.split('  ...appDataProtocolTests,').length, 2);
const originalArguments = 'options->put_AdditionalBrowserArguments(L"--disable-features=msWebOOUI,msPdfOOUI,msSmartScreenProtection --allow-insecure-localhost --disable-web-security");';
assert.equal(originalWrapper.split(originalArguments).length, 2);
assert.equal(hash(originalIdentity), hash(preciseIdentity.toString().replace('GetSystemTimePreciseAsFileTime', 'GetSystemTimeAsFileTime').replace('GetSystemTimePreciseAsFileTime', 'GetSystemTimeAsFileTime').replace(/    \/\/ The coarse system clock[^\n]*\n    \/\/[^\n]*\n/, '')), 'candidate must only change the selected clock and explanatory comment');
if (removeBrowserFlag) writeFileSync(wrapperFile, originalWrapper.replace(originalArguments, originalArguments.replace(' --disable-web-security', '')));
if (candidate) writeFileSync(identityFile, preciseIdentity);
writeFileSync(remoteFixtureFile, remoteFixture);
writeFileSync(testIndexFile, originalTestIndex
  .replace('import { appDataProtocolTests } from "./appdata-protocol.test";', 'import { appDataProtocolTests } from "./appdata-protocol.test";\nimport { namespaceAppDataCorsProbeTests } from "./namespace-appdata-cors-probe";')
  .replace('  ...appDataProtocolTests,', '  ...appDataProtocolTests,\n  ...namespaceAppDataCorsProbeTests,'));
report.inputs = {
  originalIdentitySha256: hash(originalIdentity), preciseIdentitySha256: hash(preciseIdentity),
  initialBuildIdentitySha256: hash(readFileSync(identityFile)),
  originalWrapperSha256: hash(originalWrapper), selectedWrapperSha256: hash(readFileSync(wrapperFile)),
  originalBridgeSha256: hash(readFileSync(join(root, 'scripts/namespace-windows/invoke-interactive.ps1'))),
  remoteFixtureSha256: hash(remoteFixture), originalTestIndexSha256: hash(originalTestIndex), selectedTestIndexSha256: hash(readFileSync(testIndexFile)),
  identityTestOptimization: 'Debug (same default as the original uninstaller launcher test target)',
  removedDisableWebSecurityFlag: removeBrowserFlag,
  updatedWebView2Runtime: variant === 'namespace-runtime-update',
};
const identityCache = join(output, 'identity-cache');
const fixtureEnv = { AUTO_RUN: '', AUTO_RUN_CATEGORY: '', AUTO_RUN_WGPU: '', AUTO_RUN_TEST_NAME: 'Sandboxed iframe cannot call native bridges', HUTCH_ELECTROBUN_DEVKIT_ROOT: join(packageRoot, 'dist') };
await sample();
const timer = setInterval(() => { if (activeChildPid && /^(sandbox|remote-appdata|full-native)-/.test(activeStage)) void sample(); }, 2000);
try {
  const context = await exec('pwsh', ['-NoLogo', '-NoProfile', '-Command', '$p=Get-Process -Id $PID; $c=Get-CimInstance Win32_ComputerSystem -OperationTimeoutSec 3; $o=Get-CimInstance Win32_OperatingSystem -OperationTimeoutSec 3; @{sessionId=$p.SessionId;isSystem=([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -eq "S-1-5-18");userInteractive=[Environment]::UserInteractive;priority=$p.PriorityClass.ToString();logicalProcessors=$c.NumberOfLogicalProcessors;physicalMemoryBytes=$c.TotalPhysicalMemory;osBuild=$o.BuildNumber;osCaption=$o.Caption}|ConvertTo-Json -Compress'], { timeout: 10_000 });
  report.context = JSON.parse(context.stdout);
  if (variant.startsWith('namespace-')) assert.ok(report.context.sessionId > 0 && !report.context.isSystem && report.context.userInteractive);
  const runtime = await exec('hutch', ['-p', 'JSON.stringify({platform:process.platform,arch:process.arch,bun:process.versions.bun,node:process.versions.node,executable:process.execPath})'], { cwd: packageRoot, timeout: 120_000 });
  report.hutchRuntime = JSON.parse(runtime.stdout.trim());
  assert.equal(report.hutchRuntime.bun, '1.4.4');
  assert.equal(report.hutchRuntime.node, '26.3.0');
  assert.equal(report.hutchRuntime.arch, 'x64');
  // Reuse the exact release desktop preparation before exercising its GUI
  // suites; do not introduce a second, divergent Explorer/focus setup.
  const vmWorkflow = readFileSync(join(root, '.github/workflows/test-vm.yml'), 'utf8');
  const desktopMarker = '      - name: Prepare Windows desktop shell\n';
  assert.equal(vmWorkflow.split(desktopMarker).length, 2);
  const desktopStep = vmWorkflow.split(desktopMarker)[1].split('\n      - name:')[0];
  assert.equal(desktopStep.split('        run: |\n').length, 2);
  const desktopScript = desktopStep.split('        run: |\n')[1].split('\n').map(line => {
    assert.ok(!line.trim() || line.startsWith('          '));
    return line.slice(10);
  }).join('\n');
  const desktopPath = join(output, 'original-desktop-preparation.ps1');
  writeFileSync(desktopPath, "$ErrorActionPreference = 'Stop'\n" + desktopScript);
  if (!await run('prepare-original-desktop-shell', 'pwsh', ['-NoLogo', '-NoProfile', '-File', desktopPath], { timeout: 120 })) throw new Error('Original release desktop preparation failed');
  const installed = await run('install-package-dependencies', 'hutch', ['run', 'install'], { timeout: 600 });
  const built = installed && await run('build-two-native-variants', 'hutch', ['dev:matrix', '--build-only', '--with=bun:system,cottontail:system', '--jobs=1'], { timeout: 1500 });
  if (built) {
    for (const runtime of ['bun', 'cottontail']) {
      await run(`sandbox-${runtime}`, 'hutch', ['scripts/kitchen-matrix.ts', '--launch-only', `--with=${runtime}:system`, '--timeout=1200'], { cwd: kitchen, env: fixtureEnv });
      await run(`remote-appdata-${runtime}`, 'hutch', ['scripts/kitchen-matrix.ts', '--launch-only', `--with=${runtime}:system`, '--timeout=1200'], { cwd: kitchen, env: { ...fixtureEnv, AUTO_RUN_TEST_NAME: 'Namespace remote HTTP appdata access follows per-webview permission' } });
    }
  } else {
    report.stages.push({ label: 'native-variant-tests', status: 'blocked', required: true, reason: 'Fresh build failed' });
  }
  const zig = join(packageRoot, 'vendors/zig/zig.exe');
  if (existsSync(zig)) {
    const identityArgs = ['build', 'test:process-identity', '-Dtarget=x86_64-windows-gnu', '--cache-dir', identityCache];
    writeFileSync(identityFile, originalIdentity);
    for (let attempt = 1; attempt <= 5; attempt++) await run(`identity-original-${attempt}`, zig, identityArgs, { cwd: join(packageRoot, 'src/launcher'), timeout: 600, required: false });
    writeFileSync(identityFile, preciseIdentity);
    for (let attempt = 1; attempt <= 5; attempt++) await run(`identity-precise-${attempt}`, zig, identityArgs, { cwd: join(packageRoot, 'src/launcher'), timeout: 600 });
    if (candidate && built) {
      for (const runtime of ['bun', 'cottontail']) {
        await run(`full-native-${runtime}`, 'hutch', ['scripts/kitchen-matrix.ts', '--launch-only', `--with=${runtime}:system`, '--timeout=1200'], { cwd: kitchen, env: { ...fixtureEnv, AUTO_RUN: '1', AUTO_RUN_TEST_NAME: '' } });
      }
      const uninstallEnv = { ...process.env };
      delete uninstallEnv.ELECTROBUN_WINDOWS_FOCUS;
      delete uninstallEnv.ELECTROBUN_WINDOWS_SKIP_BUILDS;
      // run() merges overrides, so remove these from the parent as well.
      delete process.env.ELECTROBUN_WINDOWS_FOCUS;
      delete process.env.ELECTROBUN_WINDOWS_SKIP_BUILDS;
      await run('full-windows-uninstaller', process.execPath, ['scripts/test-windows-uninstaller.mjs'], { env: uninstallEnv, timeout: 2400 });
    }
  } else report.stages.push({ label: 'identity-tests', status: 'blocked', required: true, reason: 'Fresh Zig toolchain unavailable' });
  if (!report.runtimeProcesses.some(row => row.belongsToRoot && row.executablePath && row.productVersion && row.securityFlagsAvailable)) report.stages.push({ label: 'actual-webview2-runtime-evidence', required: true, status: 'failed' });
  if (variant === 'namespace-runtime-update') {
    for (const runtime of ['bun', 'cottontail']) {
      const actual = report.runtimeProcesses.filter(row => row.stage === `full-native-${runtime}` && row.belongsToRoot && row.productVersion && row.securityFlagsAvailable);
      const versions = [...new Set(actual.map(row => row.productVersion))];
      const originalFlagObserved = actual.some(row => row.securityFlags['disable-web-security'] === true);
      report.stages.push({ label: `updated-runtime-with-original-browser-flags-${runtime}`, required: true,
        status: versions.length === 1 && versions[0] === report.runtimeInstall.expectedVersion && originalFlagObserved ? 'passed' : 'failed',
        expectedVersion: report.runtimeInstall.expectedVersion, observedVersions: versions, originalFlagObserved });
    }
  }
} catch (error) {
  report.stages.push({ label: 'probe-orchestration', required: true, status: 'failed', error: error.message });
} finally {
  clearInterval(timer);
  if (sampling) await sampling;
  writeFileSync(identityFile, originalIdentity);
  writeFileSync(wrapperFile, originalWrapper);
  writeFileSync(testIndexFile, originalTestIndex);
  unlinkSync(remoteFixtureFile);
  report.finishedAt = new Date().toISOString();
  report.status = report.stages.some(row => row.required && row.status !== 'passed') ? 'failed' : 'passed';
  save();
  console.log('FOCUSED_RESULT ' + JSON.stringify(report));
  process.exitCode = report.status === 'passed' ? 0 : 1;
}
