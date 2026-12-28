import test from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { pairedRecord, comparePaired, openHistory } from "./history.mjs";

const sha = digit => digit.repeat(64);
const host = {platform: "darwin", arch: "arm64", kernel: "24.6", cpu: "M4", runner: "mac-2x-60hz-ac"};
const mount = "releaseSmall.auto.mount_ms";
const change = (median, reference = 100, mad = 0) => ({blocks: 2, missingPairs: 0, unmatchedPairs: 0, median, reference, mad});
function fixture(id, delta = 0) {
  const app = {
    devkitVersion: "1.2.3",
    binarySha256: {releaseSmall: {spark: sha("a"), "libElectrobunCore.dylib": sha("b"),
      launcher: sha("d"), "libNativeWrapper.dylib": sha("9")}},
    samples: [0, 3, 4, 7].map(launchIndex => ({launchIndex, mode: "releaseSmall", values: {mount_ms: id}})),
  };
  return {
    ...app, baseline: structuredClone(app),
    samples: app.samples.map(s => ({...s, launchIndex: s.launchIndex ^ 1})),
    schemaVersion: 1, suite: "spark-studio", warmups: 1, order: "abba", seed: null,
    macOS: "15.6", arch: "arm64", requestedRenderer: "auto", idleSeconds: 60, settleSeconds: 1.5,
    workloadSha256: {"view.html": sha("3"), "style.css": sha("4"), "main.wasm": sha("e")},
    pairedDeltas: {}, balancedDeltas: {[mount]: change(delta)},
  };
}

function trial() {
  const report = fixture(1000, 12);
  // Same version and Core can serve different runners.
  report.binarySha256.releaseSmall.spark = sha("c");
  return pairedRecord(report, host);
}
const controls = deltas => deltas.map((value, i) => pairedRecord(fixture(i, value), host));

for (const [platform, target, ext, core, exe] of [
  ["linux", "linux", ".so", "libElectrobunCore.so", ""],
  ["win32", "win", ".dll", "ElectrobunCore.dll", ".exe"],
]) {
  test(`paired history validates ${platform} app files and separates OS versions`, () => {
    const data = fixture(123);
    delete data.macOS;
    Object.assign(data, {platform: target, osVersion: "1.2"});
    const machine = {...host, platform};
    for (const role of [data, data.baseline]) {
      const files = {["spark" + exe]: sha("a"), ["launcher" + exe]: sha("d"),
        [core]: sha("b"), ["libNativeWrapper" + ext]: sha("9")};
      role.binarySha256 = {releaseSmall: files, releaseFast: {...files, ["spark-guest" + ext]: sha("f")}};
      role.samples.push(...role.samples.map(s => ({...s, launchIndex: s.launchIndex + 8, mode: "releaseFast"})));
    }
    const record = pairedRecord(data, machine);
    assert.ok(record.control);
    assert.equal(record.profile.machine.osVersion, "1.2");
    assert.notEqual(record.key, pairedRecord({...data, osVersion: "1.3"}, machine).key);
    assert.throws(() => pairedRecord(data, host), /platform/);
    if (platform === "win32") for (const suite of ["spark-studio", "spark-input", "spark-editor"]) {
      const tagged = structuredClone({...data, suite});
      const all = [...tagged.samples, ...tagged.baseline.samples];
      for (const sample of all) sample.evidence = suite === "spark-studio" ? {} : {ackMethod: "wm-gettext-v1"};
      const legacy = pairedRecord(tagged, machine);
      assert.ok(!("mountMethod" in legacy.profile));
      for (const sample of tagged.samples) sample.evidence.mountMethod = "visible-hwnd-v1";
      assert.throws(() => pairedRecord(tagged, machine), /Mixed Windows mount/);
      for (const sample of tagged.baseline.samples) sample.evidence.mountMethod = "visible-hwnd-v1";
      const current = pairedRecord(tagged, machine);
      assert.equal(current.profile.mountMethod, "visible-hwnd-v1");
      assert.notEqual(current.key, legacy.key);
      assert.equal(comparePaired(current, [legacy]).priorControls, 0);
      assert.throws(() => pairedRecord({...tagged, requestedRenderer: "cpu"}, machine), /forced CPU/);
      delete all.at(-1).evidence.mountMethod;
      assert.throws(() => pairedRecord(tagged, machine), /Mixed Windows mount/);
      for (const sample of all) sample.evidence.mountMethod = "unknown";
      assert.throws(() => pairedRecord(tagged, machine), /Unknown Windows mount/);
    }
    if (platform === "win32") for (const suite of ["spark-input", "spark-editor"]) {
      const tagged = structuredClone({ ...data, suite });
      const legacy = pairedRecord(tagged, machine);
      assert.ok(!("ackMethod" in legacy.profile));
      for (const sample of tagged.samples) sample.evidence = {ackMethod: "wm-gettext-v1"};
      assert.throws(() => pairedRecord(tagged, machine), /Mixed Windows input/);
      for (const sample of tagged.baseline.samples) sample.evidence = {ackMethod: "wm-gettext-v1"};
      const current = pairedRecord(tagged, machine);
      assert.equal(current.profile.ackMethod, "wm-gettext-v1");
      assert.notEqual(current.key, legacy.key);
      delete tagged.samples.at(-1).evidence.ackMethod;
      assert.throws(() => pairedRecord(tagged, machine), /Mixed Windows input/);
      for (const sample of [...tagged.samples, ...tagged.baseline.samples]) sample.evidence.ackMethod = "";
      assert.throws(() => pairedRecord(tagged, machine), /Unknown Windows input/);
    }
    for (const role of [data, data.baseline]) {
      for (const [file, hash] of Object.entries(role.binarySha256.releaseFast)) {
        delete role.binarySha256.releaseFast[file];
        assert.throws(() => pairedRecord(data, machine), /fingerprint/);
        role.binarySha256.releaseFast[file] = hash;
      }
    }
  });
}

test("paired history matches effective settings and a fixed control across paths and candidate versions", () => {
  const original = trial();
  const data = fixture(2);
  data.devkitVersion = "1.2.4";
  data.key = "/private/old-kit";
  data.workloadSha256 = {"main.wasm": sha("E"), "style.css": sha("4"), "view.html": sha("3")};
  data.baseline.binarySha256.releaseSmall = {"libElectrobunCore.dylib": sha("B"), spark: sha("a"),
    "libNativeWrapper.dylib": sha("9"), launcher: sha("d")};
  const row = pairedRecord(data, {...host, revision: "new", runner: " mac-2x-60hz-ac "});
  assert.equal(row.key, original.key);
  assert.equal(row.control, false);
  assert.equal(original.control, false);
  assert.equal(row.baseline.devkitVersion, "1.2.3");
  assert.equal(row.candidate.devkitVersion, "1.2.4");
  assert.equal(row.profile.rounds, 4);
  assert.ok(!JSON.stringify(row).includes("/private/"));
  for (const change of [{kernel: "25"}, {cpu: "Other"}, {runner: "other"}])
    assert.notEqual(pairedRecord(data, {...host, ...change}).key, original.key);
  for (const mutate of [
    r => r.workloadSha256["main.wasm"] = sha("f"), r => r.baseline.devkitVersion = "old",
    r => r.baseline.binarySha256.releaseSmall.spark = sha("f"), r => r.requestedRenderer = "cpu",
    r => r.warmups++, r => r.suite = "spark-editor", r => r.idleSeconds = 5,
    r => r.metalTiming = {}, r => r.order = "shuffle",
  ]) {
    const changed = structuredClone(data);
    mutate(changed);
    assert.notEqual(pairedRecord(changed, host).key, original.key);
  }
  delete data.binarySha256.releaseSmall.spark;
  assert.throws(() => pairedRecord(data, host), /fingerprint/);
});

test("both guest modes and their packaged code identify the control", () => {
  const data = fixture(1);
  const single = pairedRecord(data, host);
  for (const side of [data, data.baseline]) {
    side.binarySha256.releaseFast = {...side.binarySha256.releaseSmall, "spark-guest.dylib": sha("f")};
    side.samples.push(...side.samples.map(s => ({...s, mode: "releaseFast", launchIndex: s.launchIndex + 8})));
  }
  const both = pairedRecord(data, host);
  assert.notEqual(single.key, both.key);
  assert.equal(both.profile.rounds, 4);
  assert.equal(both.control, true);
  const files = data.baseline.binarySha256;
  data.baseline.binarySha256 = {releaseFast: files.releaseFast, releaseSmall: files.releaseSmall};
  assert.equal(pairedRecord(data, host).key, both.key);
  data.binarySha256.releaseFast["spark-guest.dylib"] = sha("0");
  assert.equal(pairedRecord(data, host).control, false);
  data.baseline.samples.pop();
  assert.throws(() => pairedRecord(data, host));
});

test("advisories require five distinct A/A runs and two complete blocks per metric", () => {
  const row = trial();
  const prior = controls([0, 1, -1, 0, 1]);
  const four = prior.slice(0, 4);
  const sparse = structuredClone(prior[4]);
  sparse.balancedDeltas[mount].missingPairs = 1;
  const forged = {...row, id: "different", control: true};
  for (const history of [four, [...four, four[0], forged, {...row, id: "other"}], [...four, sparse]]) {
    const report = comparePaired(row, history);
    assert.deepEqual(report.metrics[mount], {controls: 4});
    assert.deepEqual(report.alerts, []);
  }
  const report = comparePaired(row, prior);
  assert.equal(report.metrics[mount].threshold, 10);
  assert.deepEqual(report.alerts, [mount]);
  assert.deepEqual(comparePaired(pairedRecord(fixture(99, 80), host), prior).alerts, []);
  assert.equal(comparePaired(prior[0], prior).priorControls, 4);
  row.balancedDeltas[mount].mad = 3;
  assert.deepEqual(comparePaired(row, prior).alerts, []);
  row.balancedDeltas[mount].blocks = 1;
  assert.equal(comparePaired(row, prior).metrics[mount].threshold, undefined);
});

test("control spread and worst observed drift raise the threshold within a bounded history", () => {
  const row = trial();
  const assess = deltas => comparePaired(row, controls(deltas));
  assert.equal(assess([-6,-3,0,3,6]).metrics[mount].threshold, 4 * 1.4826 * 3);
  assert.equal(assess([0,0,0,0,-22]).metrics[mount].threshold, 22);
  const expired = assess([-22, ...Array(12).fill(0)]);
  assert.equal(expired.priorControls, 12);
  assert.equal(expired.metrics[mount].threshold, 10);
});

test("idle CPU and wakeup alerts require long intervals and an absolute effect", () => {
  const cpu = "releaseSmall.auto.cpu_percent";
  const wakes = "releaseSmall.auto.interrupt_wakeups_per_s";
  for (const seconds of [5, 60]) {
    const data = fixture(99);
    data.binarySha256.releaseSmall.spark = sha("f");
    data.idleSeconds = seconds;
    data.balancedDeltas = {[cpu]: change(.001, 0), [wakes]: change(.05, 0)};
    const row = pairedRecord(data, host);
    const history = Array.from({length: 5}, (_, i) => pairedRecord({
      ...fixture(i), idleSeconds: seconds, balancedDeltas: {[cpu]: change(0, 0), [wakes]: change(0, 0)},
    }, host));
    const report = comparePaired(row, history);
    assert.deepEqual(report.alerts, seconds === 60 ? [wakes] : []);
    assert.equal(report.metrics[cpu].threshold, seconds === 60 ? .1 / 60 : undefined);
  }
});

test("idle switch counters each require more than one event over the sample interval", () => {
  const row = trial();
  const history = controls([0, 0, 0, 0, 0]);
  const names = ["voluntary", "involuntary", "context"].map(kind => "releaseSmall.cpu." + kind + "_switches_per_s");
  row.balancedDeltas = Object.fromEntries(names.map((name, i) => [name, change(i / 60, 0)]));
  for (const record of history) {
    record.balancedDeltas = Object.fromEntries(names.map(name => [name, change(0, 0)]));
  }
  const report = comparePaired(row, history);
  assert.deepEqual(report.alerts, [names[2]]);
  for (const name of names) assert.equal(report.metrics[name].threshold, 1 / 60);
});

test("opening the wrong history family or an incomplete report preserves the file", t => {
  const folder = mkdtempSync(join(tmpdir(), "perf history "));
  t.after(() => rmSync(folder, {force: true, recursive: true}));
  const file = join(folder, "paired.jsonl");
  const first = JSON.stringify(trial());
  writeFileSync(file, first);
  assert.throws(() => openHistory(file, false), /separate/);
  openHistory(file, true).append(trial());
  assert.equal(readFileSync(file, "utf8"), first+"\n"+first+"\n");
  const single = '{"key":"v1","metrics":{"mount_ms":123}}\n';
  writeFileSync(file, single);
  assert.throws(() => openHistory(file, true), /separate/);
  assert.equal(openHistory(file, false).records.length, 1);
  assert.equal(readFileSync(file, "utf8"), single);
  writeFileSync(file, single+"{");
  assert.throws(() => openHistory(file, false), SyntaxError);
  assert.equal(readFileSync(file, "utf8"), single+"{");
});
