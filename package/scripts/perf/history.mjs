import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { appendFileSync, readFileSync } from "node:fs";

const median = values => {
  const sorted = values.toSorted((a,b) => a-b);
  return (sorted[Math.floor(sorted.length / 2)] + sorted[Math.floor((sorted.length-1) / 2)]) / 2;
};

// Compare independent invocations on a single runner, never adjacent frames.
export function compare(report, history) {
  const prior = history.filter(x => x.key === report.key).slice(-12);
  const alerts = [];
  for (const [name, value] of Object.entries(report.metrics)) {
    const values = prior.map(x => x.metrics[name]).filter(Number.isFinite);
    if (values.length < 5) continue;
    const baseline = median(values);
    const mad = median(values.map(x => Math.abs(x - baseline)));
    const threshold = Math.max(0.1 * Math.abs(baseline), 4 * 1.4826 * mad);
    const worse = /per_second$|_fps$/.test(name) ? baseline-value : value-baseline;
    if (worse > threshold) alerts.push({ name, baseline, value, threshold });
  }
  return { priorRuns: prior.length, alerts };
}

// Only identical-binary A/A observations can calibrate later A/B runs.
const pairedKind = "electrobun-app-pairs-v1";

export function openHistory(file, paired) {
  let data = "";
  try { data = readFileSync(file, "utf8"); }
  catch (e) { if (e.code !== "ENOENT") throw e; }
  const records = data.split(/\r?\n/).filter(Boolean).map(s => JSON.parse(s));
  for (const record of records) {
    if (!record.key || (paired ? record.kind !== pairedKind : record.kind !== undefined))
      throw Error("Use separate JSONL files for paired and single-build history");
  }
  return {
    records,
    append(row) {
      const separator = data && !data.endsWith("\n") ? "\n" : "";
      appendFileSync(file, separator + JSON.stringify(row) + "\n");
    },
  };
}

const digest = value => createHash("sha256").update(JSON.stringify(value)).digest("hex");
const sorted = (object, normalize) => Object.fromEntries(
  Object.keys(object).sort().map(key => [key, normalize(object[key])]));
function sha(value) {
  assert.match(value, /^[\da-f]{64}$/i, "Invalid benchmark digest");
  return value.toLowerCase();
}

const targets = {
  darwin: {os: "macos", exe: "", ext: ".dylib", core: "libElectrobunCore.dylib"},
  linux: {os: "linux", exe: "", ext: ".so", core: "libElectrobunCore.so"},
  win32: {os: "win", exe: ".exe", ext: ".dll", core: "ElectrobunCore.dll"},
};
function kit(result, {exe, ext, core}) {
  assert.ok(result.devkitVersion?.trim(), "Missing devkit version");
  const binarySha256 = sorted(result.binarySha256, files => sorted(files, sha));
  for (const [mode, files] of Object.entries(binarySha256)) {
    assert.ok(mode === "releaseSmall" || mode === "releaseFast", "Unknown Spark mode");
    assert.ok(files["spark" + exe] && files["launcher" + exe] && files[core] &&
      files["libNativeWrapper" + ext] && (mode !== "releaseFast" || files["spark-guest" + ext]),
      "Incomplete Spark fingerprint");
  }
  return {devkitVersion: result.devkitVersion.trim(), binarySha256};
}

// Older automatic probes waited up to 500 ms for renderer evidence.
// Keep the original history keys when every launch used that probe.
export function windowsMountMethod(report) {
  if (report.platform !== "win") return;
  const launches = [...report.samples, ...(report.baseline?.samples ?? [])];
  const methods = new Set(launches.map(s => s.evidence?.mountMethod));
  assert.equal(methods.size, 1, "Mixed Windows mount methods");
  const [method] = methods;
  if (method !== undefined) {
    assert.equal(report.requestedRenderer, "auto", "Unexpected Windows mount method for forced CPU");
    assert.equal(method, "visible-hwnd-v1", "Unknown Windows mount method");
  }
  return method;
}

export function pairedRecord(report, {date, revision, platform, arch, kernel, cpu, runner}) {
  const target = targets[platform];
  assert.ok(target && target.os === (report.platform ?? "macos"), "Unexpected benchmark platform");
  const osVersion = platform === "darwin" ? report.macOS : report.osVersion;
  assert.ok(osVersion?.trim(), "Missing benchmark OS version");
  const baseline = kit(report.baseline, target);
  const candidate = kit(report, target);
  const modes = Object.keys(baseline.binarySha256);
  assert.deepEqual(modes, Object.keys(candidate.binarySha256));
  const rounds = report.samples.length / modes.length;
  assert.ok(Number.isInteger(rounds) && rounds > 0);
  assert.equal(report.baseline.samples.length, report.samples.length);
  for (const mode of modes) {
    for (const side of [report, report.baseline]) {
      assert.equal(side.samples.filter(s => s.mode === mode).length, rounds);
    }
  }
  const workloadSha256 = sorted(report.workloadSha256, sha);
  assert.deepEqual(Object.keys(workloadSha256), ["main.wasm", "style.css", "view.html"]);
  const profile = {
    suite: report.suite, schemaVersion: report.schemaVersion,
    machine: {platform, arch, kernel, cpu, runner: runner?.trim() || null,
      osVersion, appArch: report.arch},
    modes, rounds, warmups: report.warmups, order: report.order, seed: report.seed,
    idleSeconds: report.idleSeconds, settleSeconds: report.settleSeconds,
    requestedRenderer: report.requestedRenderer, metalTiming: !!report.metalTiming, workloadSha256,
  };
  const mountMethod = windowsMountMethod(report);
  if (mountMethod !== undefined) profile.mountMethod = mountMethod;
  // Cached cross-process captions and UI-thread replies have different costs.
  // Keep old reports readable, and never compare or pair different probes.
  if (platform === "win32" && ["spark-input", "spark-editor"].includes(report.suite)) {
    const methods = new Set([...report.samples, ...report.baseline.samples].map(s => s.evidence?.ackMethod));
    assert.equal(methods.size, 1, "Mixed Windows input acknowledgement methods");
    const [method] = methods;
    if (method !== undefined) {
      assert.equal(method, "wm-gettext-v1", "Unknown Windows input acknowledgement method");
      profile.ackMethod = method;
    }
  }
  // Use actual settings and content. Kit paths, candidate revisions and
  // command spelling vary between checkouts of the same workload.
  const key = pairedKind + ":" + digest([profile, baseline]);
  return {
    kind: pairedKind, date, revision, key, profile, baseline, candidate,
    id: digest([report.baseline.samples, report.samples]),
    control: digest(baseline) === digest(candidate),
    pairedDeltas: report.pairedDeltas, balancedDeltas: report.balancedDeltas,
    ...(profile.metalTiming && {metalTiming: {baseline: report.baseline.metalTiming, candidate: report.metalTiming}}),
  };
}

function floor(name, seconds) {
  if (name.endsWith("_ms")) return .001;
  if (name.endsWith("_bytes")) return 1;
  if (seconds >= 60) {
    // One observed event in the interval. Keep each OS counter independent.
    if (/\.(interrupt_wakeups|context_switches|voluntary_switches|involuntary_switches)_per_s$/.test(name)) return 1 / seconds;
    if (name.endsWith(".cpu_percent")) return .1 / seconds; // 1 ms of CPU
  }
  return null;
}

export function comparePaired(row, records) {
  const matched = new Map();
  const control = digest(row.baseline);
  for (const item of records) {
    if (item.key === row.key && item.control && item.id && item.id !== row.id &&
        digest(item.baseline) === control && digest(item.candidate) === control) matched.set(item.id, item);
  }
  const controls = [...matched.values()].slice(-12);
  const requiredBlocks = Math.floor(row.profile.rounds / 2);
  const eligible = result => requiredBlocks >= 2 && result?.blocks === requiredBlocks &&
    result.missingPairs === 0 && [result.median, result.mad, result.reference].every(Number.isFinite);
  const metrics = {};
  const alerts = [];
  for (const [name, current] of Object.entries(row.balancedDeltas)) {
    const history = controls.map(c => c.balancedDeltas[name]).filter(eligible);
    const minimum = floor(name, row.profile.idleSeconds);
    const metric = metrics[name] = {controls: history.length};
    if (minimum === null || history.length < 5 || !eligible(current)) continue;
    const deltas = history.map(h => h.median);
    const center = median(deltas);
    const mad = median(deltas.map(delta => Math.abs(delta - center)));
    // A signed difference can be near zero. Apply the relative floor to
    // the control measurement itself, never to the difference.
    const reference = median(history.map(h => h.reference));
    const threshold = Math.max(minimum, .1 * reference, ...deltas.map(Math.abs),
      Math.abs(center) + 4 * 1.4826 * mad);
    Object.assign(metric, {reference, center, mad, threshold});
    if (!row.control && current.median - current.mad > threshold) alerts.push(name);
  }
  return {priorControls: controls.length, metrics, alerts};
}
