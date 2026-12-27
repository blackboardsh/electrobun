import test from "node:test";
import assert from "node:assert/strict";
import { compare } from "./run.mjs";
test("alerts require matched history and account for noise and direction", () => {
  const current = {key:"mac", metrics:{time_ms:15,requests_per_second:70,noisy:15,better:1}};
  const samples = [5,8,10,12,15].map(noisy => ({key:"mac",metrics:{time_ms:10,requests_per_second:100,noisy,better:10}}));
  assert.deepEqual(compare(current,samples.slice(1)).alerts,[]);
  assert.equal(compare({...current,key:"win"},samples).priorRuns,0);
  assert.deepEqual(compare(current,samples).alerts.map(a=>a.name),["time_ms","requests_per_second"]);
});

import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
test("paired comparisons cannot contaminate single-build histories", () => {
  for (const flags of [[], ["--editor"], ["--input", "--metal-timing"]]) {
    const result = spawnSync(process.execPath, [
      fileURLToPath(new URL("./run.mjs", import.meta.url)), "--suite", "app", ...flags,
      "--baseline-devkit", "control", "--runner", "local", "--history", "unused",
    ], {encoding:"utf8"});
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /Keep paired comparisons separate/);
  }
});

test("paired history requires app comparisons and a runner label before launch", () => {
  for (const [flags, error] of [
    [[], /requires --baseline-devkit/],
    [["--baseline-devkit", "control"], /Specify --runner/],
    [["--baseline-devkit", "control", "--runner", " "], /Specify --runner/],
    [["--baseline-devkit", "control", "--history", "other"], /Keep paired comparisons separate/],
  ]) {
    const result = spawnSync(process.execPath, [
      fileURLToPath(new URL("./run.mjs", import.meta.url)), "--suite", "app",
      "--paired-history", "unused", ...flags,
    ], {encoding:"utf8"});
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, error);
  }
});

test("Metal timing is specific to the app suite", () => {
  for (const suite of ["ui", "ipc"]) {
    const result = spawnSync(process.execPath, [
      fileURLToPath(new URL("./run.mjs", import.meta.url)), "--suite", suite, "--metal-timing",
    ], {encoding:"utf8"});
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /Unsupported flag .*metal-timing/);
  }
});
