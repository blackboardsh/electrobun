import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { prepareSmokeTemplateRuntime } from './template-runtime.mjs';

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
