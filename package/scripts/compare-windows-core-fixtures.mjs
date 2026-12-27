// Same-runner diagnostic only. Production always executes the full matrix once.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { synchronizationFixtures, windowsTargets } from "./windows-core-fixtures.mjs";

const records = ["staged", "local"].map(kind => {
  const data = JSON.parse(readFileSync(join(process.argv[2], kind, "results.json"), "utf8"));
  const { startedAt, completedAt, builds, fixtureDigest, runs, ...settings } = data;
  assert.equal(settings.status, "passed");
  assert.equal(settings.coverage, "architecture");
  assert.deepEqual(settings.targets, windowsTargets);
  assert.equal(settings.platform, "win32");
  assert.equal(settings.machine, "arm64");
  const fixtures = synchronizationFixtures(windowsTargets);
  assert.equal(builds.length, kind === "local" ? fixtures.length : 0);
  if (kind === "staged") assert.match(fixtureDigest, /^[a-f0-9]{64}$/);
  else assert.equal(fixtureDigest, undefined);
  let index = 0;
  for (const { target, optimize, fixture } of fixtures) {
    const repetitions = fixture === "adapter" ? 100 : 5;
    for (let iteration = 1; iteration <= repetitions; ++iteration) {
      const row = runs[index++];
      assert.deepEqual([row.target, row.optimize, row.fixture, row.iteration, row.timedOut, row.code],
        [target, optimize, fixture, iteration, false, 0]);
    }
  }
  assert.equal(index, runs.length);
  console.log({kind, processes: index, elapsedMs: Date.parse(completedAt) - Date.parse(startedAt),
    compileMs: builds.reduce((n, result) => n + result.elapsedMs, 0)});
  return {settings, output: runs.map(({elapsedMs, ...result}) => result)};
});
const [staged, local] = records;
assert.deepEqual(staged.settings, local.settings);
staged.output.forEach((result, i) => assert.deepEqual(result, local.output[i], "Different run " + (i+1)));
