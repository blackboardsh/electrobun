import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

// Only disposable smoke projects use this override. Published templates keep
// their configured runtime; their downloaded pins are checked before calling.
export function prepareSmokeTemplateRuntime({ project, output }) {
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
    writeFileSync(path, source);
  }
  const hash = text => createHash('sha256').update(text).digest('hex');
  const record = { previousRuntime, runtime: previousRuntime === 'cottontail' ? 'bun' : previousRuntime,
    modified: source !== original, originalConfigSha256: hash(original), configSha256: hash(source) };
  writeFileSync(join(output, 'runtime-selection.json'), JSON.stringify(record, null, 2));
  return record;
}
