import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { appendFileSync, existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { systemTarBinary } from '../../package/scripts/windows-tar.mjs';

assert.equal(process.platform, 'win32', 'Run the real archive probe only on Windows CI');
assert.equal(process.env.CI, 'true');
const root = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
const output = process.env.ELECTROBUN_RUST_PROBE_OUTPUT;
assert.ok(output);
const source = readFileSync(join(root, 'package/src/shared/cef-version.ts'), 'utf8');
const cef = source.match(/^export const CEF_VERSION = `([^`]+)`;/m)?.[1];
const chromium = source.match(/^export const CHROMIUM_VERSION = `([^`]+)`;/m)?.[1];
assert.match(cef ?? '', /^\d+\.\d+\.\d+\+g[0-9a-f]+$/);
assert.match(chromium ?? '', /^\d+\.\d+\.\d+\.\d+$/);
const filename = `cef_binary_${cef}+chromium-${chromium}_windows64_minimal.tar.bz2`;
const archive = join(root, 'package/vendors', filename);
const destination = join(root, 'package/vendors', 'CEF probe 用戶 [absolute path]');
const executable = systemTarBinary();
const report = { status: 'running', cef, chromium, executable, startedAt: new Date().toISOString() };
const save = () => writeFileSync(join(output, 'cef-report.json'), JSON.stringify(report, null, 2));
const phase = (name, event) => {
  const record = { timestamp: new Date().toISOString(), phase: `cef-${name}`, event };
  appendFileSync(join(output, 'phases.ndjson'), JSON.stringify(record) + '\n');
  console.log('CEF_PROBE ' + JSON.stringify(record));
};
function run(command, args, timeout) {
  const result = spawnSync(command, args, { cwd: join(root, 'package'), stdio: 'inherit', timeout });
  if (result.error) throw result.error;
  assert.equal(result.status, 0, `${command} failed with ${result.status}/${result.signal}`);
}
save();
try {
  assert.equal(existsSync(archive), false, 'CEF archive must be downloaded cold');
  assert.equal(existsSync(destination), false, 'CEF destination must be empty');
  mkdirSync(destination, { recursive: true });
  phase('download', 'start');
  run('curl.exe', ['--fail', '--location', '--retry', '2', '--retry-delay', '2', '--retry-all-errors',
    '--connect-timeout', '30', '--max-time', '180', '--retry-max-time', '210',
    `https://cef-builds.spotifycdn.com/${encodeURIComponent(filename)}`, '--output', archive], 240000);
  report.archiveBytes = statSync(archive).size;
  assert.ok(report.archiveBytes > 50 * 1024 * 1024, 'Production CEF download size check');
  phase('download', 'finish');
  phase('extract', 'start');
  // Preserve production CEF flags, including stripping its single root folder.
  run(executable, ['-xjf', archive, '--strip-components=1', '-C', destination], 180000);
  phase('extract', 'finish');
  report.files = ['CMakeLists.txt', 'include/cef_version.h', 'Release/libcef.dll'].map(name => {
    const path = join(destination, name);
    assert.ok(statSync(path).size > 0, `Missing extracted CEF payload ${name}`);
    const bytes = readFileSync(path);
    if (name.endsWith('.dll')) {
      assert.equal(bytes.toString('ascii', 0, 2), 'MZ');
      const pe = bytes.readUInt32LE(0x3c);
      assert.equal(bytes.toString('ascii', pe, pe + 4), 'PE\0\0');
      assert.equal(bytes.readUInt16LE(pe + 4), 0x8664, 'CEF must be native x64');
    }
    return { name, bytes: bytes.length, sha256: createHash('sha256').update(bytes).digest('hex') };
  });
  report.status = 'passed';
} catch (error) {
  report.status = 'failed';
  report.error = error.message;
  process.exitCode = 1;
} finally {
  report.finishedAt = new Date().toISOString();
  save();
  console.log(JSON.stringify(report));
}
// Leave payloads only in this disposable runner's vendors directory. Uploads
// retain the small report/phase files, never the downloaded SDK or bridge capsule.
