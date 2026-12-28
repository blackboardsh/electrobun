import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { pairedRecord } from "../history.mjs";
import { plan, releaseUrls } from "./published.mjs";
import { collect, summarize } from "./published-history.mjs";

const baseline = "0.0.0-beta.1", changed = "0.0.0-beta.2";
const metric = "releaseSmall.cpu.mount_ms";
const modes = ["releaseSmall", "releaseFast"];
const hash = "e".repeat(64);
const machine = {platform: "linux", arch: "x64", cpu: "test", kernel: "test", runner: "linux-x64-local-test"};
const write = (file, data) => writeFileSync(file, JSON.stringify(data));

function fixture(t, index, {candidate = baseline, runner = machine.runner, controls = false,
    workload = "startup", counter = "mount_ms"} = {}) {
  const keyName = "releaseSmall.cpu." + counter;
  const dir = mkdtempSync(join(tmpdir(), "studio-replay-"));
  t.after(() => rmSync(dir, {recursive: true, force: true}));
  const config = plan({STUDIO_TARGET: "linux-x64", STUDIO_VERSION: candidate, STUDIO_BASELINE: baseline,
    STUDIO_CPU: "true", STUDIO_SAMPLES: controls ? "4+controls" : "4", STUDIO_WORKLOAD: workload}, "linux", "x64");
  const releases = [...new Set([candidate, baseline])].map(version => ({version, size: 1, sha256: hash,
    indexSha256: hash, ...releaseUrls(version, "linux", "x64")}));
  write(join(dir, "releases.json"), {...config, releases});
  for (let i = config.controls ?? 0; i >= 0; i--) {
    const version = i ? baseline : candidate;
    const n = index - i, delta = version === baseline ? 0 : 30;
    const files = {spark: hash, launcher: hash, "libElectrobunCore.so": hash, "libNativeWrapper.so": hash};
    const app = (devkitVersion, role) => ({
      devkitVersion, binarySha256: {releaseSmall: files, releaseFast: {...files, "spark-guest.so": hash}},
      samples: Array.from({length: 8}, (_, k) => ({launchIndex: 2*k + (role ^ ((k >> 1) & 1)),
        mode: modes[(k ^ (k >> 1)) & 1], values: {[counter]: 100 + n + role*delta}})),
    });
    const report = {...app(version, 1), baseline: app(baseline, 0), date: new Date(1000*n).toISOString(),
      revision: "a".repeat(40), suite: "spark-studio", schemaVersion: 1, platform: "linux", osVersion: "test",
      arch: "x64", warmups: 1, order: "abba", seed: null, idleSeconds: workload === "idle" ? 60 : 5,
      settleSeconds: 1.5, requestedRenderer: "cpu",
      workloadSha256: {"main.wasm": hash, "style.css": hash, "view.html": hash},
      metrics: {[keyName]: 100 + n + delta}, pairedComparison: {alerts: ["stale"]},
      balancedDeltas: {[keyName]: {median: delta, mad: 0, reference: 100+n, blocks: 2, missingPairs: 0, unmatchedPairs: 0}},
    };
    const {kind, id, key, profile, control} = pairedRecord(report, {...machine, runner});
    const file = workload + (i ? "-control-" + (6-i) : "") + ".json";
    write(join(dir, file), {...report, key, pairing: {kind, id, profile, control}});
  }
  return dir;
}

test("replay five controls from one calibration, ignore stale alerts and deduplicate repeated archives", t => {
  const dir = fixture(t, 8, {candidate: changed, controls: true});
  const rows = collect([dir, dir]);
  assert.equal(rows.length, 6);
  const result = summarize(rows);
  assert.deepEqual(result.map(row => row.priorControls), [0, 1, 2, 3, 4, 5]);
  assert.equal(result[5].metrics[metric].threshold, 10.5);
  assert.deepEqual(result[5].alerts, [metric]);
  assert.deepEqual(result[4].alerts, []);
});

test("chronology, control-only matching and unique hosted runs survive archive reordering", t => {
  const dirs = [1, 2, 3, 4].map(i => fixture(t, i));
  dirs.push(fixture(t, 5, {candidate: changed}), fixture(t, 6), fixture(t, 7, {candidate: changed}),
    fixture(t, 8, {candidate: changed, runner: "linux-x64-100-1"}));
  const rows = collect(dirs);
  assert.deepEqual(collect([...dirs.reverse(), ...dirs]), rows);
  const result = summarize(rows);
  assert.deepEqual(result[4].alerts, []);
  assert.equal(result[4].priorControls, 4);
  assert.deepEqual(result[6].alerts, [metric]);
  assert.equal(result[7].priorControls, 0);
});

test("only long idle controls qualify Linux switch rates and stay separate from short startup runs", t => {
  const options = {candidate: changed, controls: true, counter: "context_switches_per_s"};
  const short = fixture(t, 6, options);
  const idle = fixture(t, 12, {...options, workload: "idle"});
  const reports = summarize(collect([idle, short])).filter(row => !row.control);
  const name = "releaseSmall.cpu.context_switches_per_s";
  assert.deepEqual(reports.map(row => [row.idleSeconds, row.priorControls, row.alerts]),
    [[5, 5, []], [60, 5, [name]]]);
  assert.equal(reports[0].metrics[name].threshold, undefined);
  assert.ok(reports[1].metrics[name].threshold > 0);
});

test("reject damaged samples, inconsistent receipts and missing calibration launches", t => {
  const dir = fixture(t, 10, {controls: true});
  const file = join(dir, "startup.json");
  const report = JSON.parse(readFileSync(file));
  report.samples[0].values.mount_ms++;
  write(file, report);
  assert.throws(() => collect([dir]), /sample identity/);
  const other = fixture(t, 11, {controls: true});
  const receipt = join(other, "releases.json");
  const metadata = JSON.parse(readFileSync(receipt));
  metadata.releases[0].sha256 = "0".repeat(64);
  write(receipt, metadata);
  assert.throws(() => collect([fixture(t, 1), other]), /Conflicting release/);
  rmSync(join(other, "startup-control-4.json"));
  assert.throws(() => collect([other]), /ENOENT/);
});
