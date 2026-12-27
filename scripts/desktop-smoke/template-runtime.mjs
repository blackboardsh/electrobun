import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

// Exercise both installer fields in one of the existing build-only projects.
// The second item checks Hutch's default role/rank and the first includes
// macOS-only metadata that must not leak into the Windows/Linux resource.
const launchProbe = {
  urlSchemes: ['eb-smoke+link'],
  fileAssociations: [
    { name: 'Sketch & 絵', ext: ['ebsketch'], mimeTypes: ['application/x-eb-sketch'],
      role: 'Editor', rank: 'Alternate', uti: 'org.example.sketch' },
    { name: 'Archive', ext: ['eb.tar.gz'] },
  ],
};

export function checkLaunchMetadata(resources, enabled) {
  assert.ok(existsSync(join(resources, 'version.json')), 'Missing bundle version metadata');
  const path = join(resources, 'launch-associations.json');
  if (!enabled) {
    assert.ok(!existsSync(path), 'Unexpected launch registration for an unconfigured app');
    return;
  }
  assert.deepEqual(JSON.parse(readFileSync(path, 'utf8')), {
    schemaVersion: 1,
    urlSchemes: ['eb-smoke+link'],
    fileAssociations: [
      { name: 'Sketch & 絵', ext: ['ebsketch'], mimeTypes: ['application/x-eb-sketch'], role: 'Editor', rank: 'Alternate' },
      { name: 'Archive', ext: ['eb.tar.gz'], mimeTypes: [], role: 'Viewer', rank: 'Default' },
    ],
  });
}

// Only disposable smoke projects use this override. Published templates keep
// their configured runtime; their downloaded pins are checked before calling.
export function prepareSmokeTemplateRuntime({ project, output, probeLaunch = false }) {
  const path = join(project, 'electrobun.config.ts');
  const original = readFileSync(path, 'utf8');
  const selectors = [...original.matchAll(/\bmainProcess\s*:\s*(['"])([^'"]+)\1/g)];
  assert.equal(selectors.length, 1, 'Smoke template must declare one main-process runtime');
  const previousRuntime = selectors[0][2];
  let source = original;
  if (previousRuntime === 'cottontail') {
    // These UI fixtures differ only by their runtime and retain the original
    // entrypoint, native GPU configuration and application sources. Fail on
    // new runtime-specific options instead of silently discarding them.
    assert.ok(!/\bbun\s*:\s*\{/.test(original), 'Smoke template already has a Bun configuration');
    const entries = [...original.matchAll(/\bcottontail\s*:\s*\{\s*entrypoint\s*:\s*(['"])([^'"]+)\1\s*,?\s*\}/g)];
    assert.equal(entries.length, 1, 'Smoke template Cottontail configuration must contain only its entrypoint');
    source = original.replace(selectors[0][0], 'mainProcess: "bun"')
      .replace(entries[0][0], entries[0][0].replace(/^cottontail/, 'bun'));
  }
  if (probeLaunch) {
    const apps = [...source.matchAll(/\bapp\s*:\s*\{/g)];
    assert.equal(apps.length, 1, 'Expected one app declaration in the build-only launch probe');
    assert.doesNotMatch(source, /\b(?:urlSchemes|fileAssociations)\s*:/);
    source = source.replace(apps[0][0], match => match + JSON.stringify(launchProbe).slice(1, -1) + ',');
  }
  if (source !== original) writeFileSync(path, source);
  const hash = text => createHash('sha256').update(text).digest('hex');
  const record = { previousRuntime, runtime: previousRuntime === 'cottontail' ? 'bun' : previousRuntime,
    modified: source !== original, originalConfigSha256: hash(original), configSha256: hash(source) };
  writeFileSync(join(output, 'runtime-selection.json'), JSON.stringify(record, null, 2));
  return record;
}
