// Replay complete, trusted Studio artifacts. Never fetch a release, execute an
// archive command, or use recorded alerts as evidence for another comparison.
import assert from "node:assert/strict";
import { lstatSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { comparePaired, pairedRecord } from "../history.mjs";
import { plan, releaseUrls } from "./published.mjs";

function read(file) {
  const stat = lstatSync(file);
  assert.ok(stat.isFile() && stat.size <= 64 * 1024 * 1024, "Expected a regular Studio report");
  return JSON.parse(readFileSync(file, "utf8"));
}

function configuration(directory, receipts) {
  const {releases, ...config} = read(join(directory, "releases.json"));
  const {candidate, baseline, jobs, controls, target, platform, arch} = config;
  assert.ok(baseline, "Published history requires paired reports");
  // Validate against the workflow's allowed jobs before using any file names.
  const [{name, args}] = jobs;
  const expected = plan({
    STUDIO_VERSION: candidate, STUDIO_BASELINE: baseline, STUDIO_TARGET: target,
    STUDIO_CPU: String(args.includes("--cpu")), STUDIO_WORKLOAD: jobs.length === 1 ? name : "all",
    STUDIO_SAMPLES: controls ? "4+controls" : args[args.indexOf("--samples") + 1],
  }, platform, arch);
  assert.deepEqual(config, expected, "Unexpected published Studio plan");
  assert.deepEqual(releases.map(r => r.version), [...new Set([candidate, baseline])]);
  for (const {version, indexUrl, url, size, sha256, indexSha256} of releases) {
    assert.deepEqual({indexUrl, url}, releaseUrls(version, platform, arch), "Unexpected release URLs");
    assert.ok(Number.isSafeInteger(size) && size > 0 && size <= 512 * 1024 * 1024);
    for (const digest of [sha256, indexSha256]) assert.match(digest, /^[a-f0-9]{64}$/);
    const receipt = {size, sha256, indexSha256};
    if (receipts.has(url)) assert.deepEqual(receipts.get(url), receipt, "Conflicting release receipts");
    receipts.set(url, receipt);
  }
  return expected;
}

function record(report, config, job, control) {
  const {date, revision, pairing} = report;
  assert.equal(new Date(date).toISOString(), date);
  assert.match(revision, /^[a-f0-9]{40}$/);
  const {machine} = pairing.profile;
  const row = pairedRecord(report, {date, revision, ...machine});
  const {kind, id, profile} = row;
  assert.deepEqual(pairing, {kind, id, profile, control: row.control}, "Unexpected Studio sample identity");
  assert.equal(report.key, row.key, "Unexpected Studio profile or baseline");
  assert.equal(machine.platform, config.platform);
  assert.equal(machine.arch, config.arch);
  assert.equal(machine.appArch, config.arch);
  assert.ok(machine.runner.startsWith(config.target + "-") && machine.runner !== config.target + "--",
    "A runner identity is required");
  assert.equal(row.baseline.devkitVersion, config.baseline);
  assert.equal(row.candidate.devkitVersion, control ? config.baseline : config.candidate);
  if (control) assert.ok(row.control, "Mismatched A/A binaries");
  const {args} = job;
  assert.equal(profile.rounds, Number(args[args.indexOf("--samples") + 1]));
  assert.equal(profile.order, "abba");
  assert.deepEqual(profile.modes, ["releaseFast", "releaseSmall"]);
  assert.equal(profile.requestedRenderer, args.includes("--cpu") ? "cpu" : "auto");
  assert.equal(profile.metalTiming, args.includes("--metal-timing"));
  assert.equal(profile.suite, args.includes("--editor") ? "spark-editor" : args.includes("--input") ? "spark-input" : "spark-studio");
  assert.equal(profile.idleSeconds, args.includes("--idle-seconds") ? Number(args[args.indexOf("--idle-seconds") + 1]) : 0);
  assert.ok(Object.keys(report.metrics).length && Object.keys(report.metrics).every(name => Object.hasOwn(row.balancedDeltas, name)),
    "Missing balanced metrics");
  for (const [name, d] of Object.entries(row.balancedDeltas)) {
    assert.ok([d.blocks, d.missingPairs, d.unmatchedPairs].every(n => Number.isInteger(n) && n >= 0));
    assert.equal(2 * d.blocks + d.missingPairs + d.unmatchedPairs, profile.rounds, "Incomplete metric " + name);
    if (d.blocks) assert.ok([d.median, d.mad, d.reference].every(Number.isFinite) && d.mad >= 0);
  }
  return row;
}

export function collect(directories) {
  const receipts = new Map(), rows = new Map();
  for (const directory of directories) {
    const config = configuration(directory, receipts);
    const count = config.controls ?? 0;
    for (const job of config.jobs) {
      const prior = [];
      for (let i = 0; i <= count; i++) {
        const control = i < count;
        const file = job.name + (control ? "-control-" + (i + 1) : "") + ".json";
        const row = record(read(join(directory, file)), config, job, control);
        if (control) prior.push(row);
        else if (count) {
          assert.ok(prior.every(c => c.date < row.date), "Controls must precede the comparison");
          assert.equal(comparePaired(row, prior).priorControls, count, "Incomplete calibration");
        }
        if (rows.has(row.id)) assert.deepEqual(rows.get(row.id), row, "Conflicting copies of a Studio observation");
        rows.set(row.id, row);
      }
    }
  }
  const compare = (a, b) => a < b ? -1 : a > b ? 1 : 0;
  return [...rows.values()].sort((a, b) => compare(a.date, b.date) || compare(a.id, b.id));
}

export function summarize(rows) {
  const history = new Map();
  return rows.map(row => {
    const controls = history.get(row.key) ?? [];
    const {priorControls, metrics, alerts} = comparePaired(row, controls.filter(c => c.date < row.date));
    if (row.control) {
      controls.push(row);
      history.set(row.key, controls);
    }
    const {date, revision, id, key, profile, control} = row;
    return {date, revision, id, key, runner: profile.machine.runner, suite: profile.suite,
      ackMethod: profile.ackMethod, mountMethod: profile.mountMethod,
      renderer: profile.requestedRenderer, metalTiming: profile.metalTiming, idleSeconds: profile.idleSeconds,
      rounds: profile.rounds, baseline: row.baseline.devkitVersion, candidate: row.candidate.devkitVersion,
      control, priorControls, alerts,
      metrics: Object.fromEntries(Object.entries(metrics).map(([name, {threshold, controls}]) => {
        const {median, mad, blocks} = row.balancedDeltas[name];
        return [name, {median, mad, blocks, controls, threshold}];
      }))};
  });
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const {values, positionals} = parseArgs({options: {jsonl: {type: "boolean"}}, allowPositionals: true});
  assert.ok(positionals.length, "Provide one or more extracted Studio artifact directories");
  const rows = collect(positionals);
  if (values.jsonl) for (const row of rows) console.log(JSON.stringify(row));
  else console.log(JSON.stringify({schemaVersion: 1, observations: summarize(rows)}));
}
