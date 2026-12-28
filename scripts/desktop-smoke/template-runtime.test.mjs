import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { checkLaunchMetadata, prepareSmokeTemplateRuntime } from './template-runtime.mjs';

const hash = source => createHash('sha256').update(source).digest('hex');
async function config(source) {
  return (await import(`data:text/javascript,${encodeURIComponent(stripTypeScriptTypes(source))}`)).default;
}
function fixture(t, source) {
  const root = mkdtempSync(join(tmpdir(), 'electrobun-smoke-runtime-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const project = join(root, 'project'), output = join(root, 'evidence');
  mkdirSync(project); mkdirSync(output);
  const path = join(project, 'electrobun.config.ts');
  writeFileSync(path, source);
  return { project, output, path };
}

for (const id of ['ui-wgpu', 'ui-color-picker', 'ui-launcher']) {
  test(`${id} smoke uses Bun with the identical entrypoint and native GPU settings`, async t => {
    const url = new URL(`../../templates/${id}/electrobun.config.ts`, import.meta.url);
    const source = readFileSync(url, 'utf8');
    const original = await config(source);
    const f = fixture(t, source);
    const record = prepareSmokeTemplateRuntime(f);
    const modified = readFileSync(f.path, 'utf8');
    const actual = await config(modified);
    const { cottontail, ...build } = original.build;
    assert.deepEqual(actual, { ...original, build: { ...build, mainProcess: 'bun', bun: cottontail } });
    assert.equal(readFileSync(url, 'utf8'), source, 'the published template must remain unchanged');
    assert.deepEqual(record, { previousRuntime: 'cottontail', runtime: 'bun', modified: true,
      originalConfigSha256: hash(source), configSha256: hash(modified) });
    assert.deepEqual(JSON.parse(readFileSync(join(f.output, 'runtime-selection.json'), 'utf8')), record);
  });
}

for (const id of ['bunny', 'zig-wgpu', 'odin-fluid-wgpu', 'rust-flock-wgpu', 'go-maze-wgpu']) {
  test(`${id} keeps its original runtime and configuration bytes`, async t => {
    const source = readFileSync(new URL(`../../templates/${id}/electrobun.config.ts`, import.meta.url), 'utf8');
    const f = fixture(t, source);
    const record = prepareSmokeTemplateRuntime(f);
    assert.equal(record.runtime, (await config(source)).build.mainProcess);
    assert.equal(record.modified, false);
    assert.equal(record.configSha256, record.originalConfigSha256);
    assert.equal(readFileSync(f.path, 'utf8'), source);
  });
}

test('ambiguous or runtime-specific template options fail before changing the project', t => {
  for (const source of [
    'export default { build: { mainProcess: "cottontail", cottontail: { entrypoint: "src/main.ts", capabilities: ["hashing"] } } };',
    'export default { build: { mainProcess: "cottontail", cottontail: { entrypoint: "src/main.ts" }, bun: { entrypoint: "other.ts" } } };',
    'export default { build: { mainProcess: "cottontail", mainProcess: "bun", cottontail: { entrypoint: "src/main.ts" } } };',
    'export default { build: {} };',
  ]) {
    const f = fixture(t, source);
    assert.throws(() => prepareSmokeTemplateRuntime(f));
    assert.equal(readFileSync(f.path, 'utf8'), source);
  }
});

test('build-only launch probe checks the opt-in installer contract without modifying published templates', async t => {
  const url = new URL('../../templates/ui-launcher/electrobun.config.ts', import.meta.url);
  const original = readFileSync(url, 'utf8');
  const f = fixture(t, original);
  const record = prepareSmokeTemplateRuntime({ ...f, probeLaunch: true });
  const modified = readFileSync(f.path, 'utf8');
  const { app, build } = await config(modified);
  assert.equal(build.mainProcess, 'bun');
  assert.equal(app.name, 'ui-launcher');
  assert.equal(app.fileAssociations[0].uti, 'org.example.sketch');
  assert.equal(record.configSha256, hash(modified));
  assert.equal(readFileSync(url, 'utf8'), original);

  const resource = join(f.output, 'launch-associations.json');
  assert.throws(() => checkLaunchMetadata(f.output, false), /version metadata/);
  writeFileSync(join(f.output, 'version.json'), '{}');
  checkLaunchMetadata(f.output, false);
  assert.throws(() => checkLaunchMetadata(f.output, true), { code: 'ENOENT' });
  const payload = {
    schemaVersion: 1, urlSchemes: app.urlSchemes,
    fileAssociations: app.fileAssociations.map(({ uti, ...association }) =>
      ({ mimeTypes: [], role: 'Viewer', rank: 'Default', ...association })),
  };
  writeFileSync(resource, JSON.stringify(payload));
  checkLaunchMetadata(f.output, true);
  assert.throws(() => checkLaunchMetadata(f.output, false), /Unexpected launch registration/);
  for (const invalid of [{ schemaVersion: 2 }, { urlSchemes: [] }, { fileAssociations: [] }, { app }]) {
    writeFileSync(resource, JSON.stringify({ ...payload, ...invalid }));
    assert.throws(() => checkLaunchMetadata(f.output, true), assert.AssertionError);
  }
});
