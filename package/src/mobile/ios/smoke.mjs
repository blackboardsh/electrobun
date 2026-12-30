// Use an isolated simulator. Avoid installing into a developer's own booted device.
import { execFileSync } from 'node:child_process';
import { readFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';

const apps = process.argv.slice(2);
const family = process.env.SPARK_SMOKE_FAMILY ?? 'iPhone';
if (!['iPhone','iPad'].includes(family)) throw Error('Expected iPhone or iPad');
const prefix = family === 'iPad' ? 'spark-ios-ipad' : 'spark-ios';
if (!apps.length) throw new Error('Provide at least one simulator .app path');
async function check(app, device) {
  const id = execFileSync('plutil', ['-extract', 'CFBundleIdentifier', 'raw', join(app, 'Info.plist')], {encoding:'utf8'}).trim();
  console.log('Checking', id);
  sim('install', device, app);
  console.log(sim('launch', device, id, '--spark-smoke'));
  const dir = sim('get_app_container', device, id, 'data');
  let ready = false;
  for (let i = 0; i < 120 && !ready; i++) {
    await delay(500);
    ready = await readFile(join(dir, 'tmp/spark-ready'), 'utf8').catch(() => '') === 'ready';
  }
  if (ready) await delay(1500);
  sim('io', device, 'screenshot', apps.length === 1 ? `${prefix}.png` : `${prefix}-${id}.png`);
  if (!ready) throw new Error('Spark did not report ready in WKWebView');
  console.log('Spark ready inside simulator WKWebView');
}
const sim = (...args) => execFileSync('xcrun', ['simctl', ...args], { encoding: 'utf8', timeout: 600000 }).trim();
const { devices } = JSON.parse(sim('list', 'devices', 'available', '-j'));
const [runtime, model] = Object.entries(devices)
  .filter(([key]) => key.includes('.iOS-'))
  .sort(([a],[b]) => b.localeCompare(a, 'en', { numeric:true }))
  .map(([key, phones]) => [key, phones.find(phone => phone.deviceTypeIdentifier?.includes(`.${family}-`))])
  .find(([, phone]) => phone) ?? [];
if (!model) throw new Error(`Install a ${family} simulator in Xcode`);
const device = sim('create', 'Spark Probe', model.deviceTypeIdentifier, runtime);
try {
  console.log('Booting', runtime, model.deviceTypeIdentifier);
  sim('bootstatus', device, '-b');
  for (const path of apps) await check(resolve(path), device);
} finally {
  try { sim('shutdown', device); } finally { sim('delete', device); }
}
