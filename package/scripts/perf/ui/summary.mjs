import assert from "node:assert/strict";

const scenarios = [
  "badge_1280x720", "panel_1280x720", "badge_2560x1440", "panel_2560x1440",
  "typing", "scroll", "resize",
];

export function summarize(csv, count) {
  const metrics = {};
  const samples = {};
  const budgets = {};
  const rows = Object.fromEntries(scenarios.map(name => [name, 0]));
  for (const line of csv.trim().split(/\r?\n/)) {
    const [kind, ...args] = line.split(",");
    assert(args.every(arg => /^\d+$/.test(arg) && Number.isSafeInteger(Number(arg))), "invalid numeric field");
    const data = args.map(Number);
    const raster = kind === "badge" || kind === "panel";
    const name = raster ? kind + "_" + data[0] + "x" + data[1] : kind;
    assert(scenarios.includes(name) && data.length === (raster ? 9 : 3), "invalid sample");
    assert.equal(data[raster ? 2 : 0], rows[name]++, "out-of-order sample");
    const fields = raster
      ? ["commands", "update_ms", "fresh_ms", "retained_full_ms", "damage_ms", "dirty_pixels"]
      : ["update_ms", "cpu_frame_ms"];
    for (const [i, field] of fields.entries()) {
      const value = data[i + (raster ? 3 : 1)];
      const key = name + "_" + field;
      (samples[key] ??= []).push(field.endsWith("_ms") ? value / 1e6 : value);
    }
  }
  for (const name of scenarios) assert.equal(rows[name], count, "missing samples for " + name);
  for (const [key, values] of Object.entries(samples)) {
    if (!key.endsWith("_ms")) continue;
    const sorted = [...values].sort((a, b) => a - b);
    metrics[key + "_median"] = (sorted[Math.floor((count - 1) / 2)] + sorted[Math.floor(count / 2)]) / 2;
    metrics[key + "_p95"] = sorted[Math.ceil(0.95 * count) - 1];
    if (key.endsWith("_cpu_frame_ms")) {
      budgets[key] = Object.fromEntries([60, 120].map(hz => [
        hz, sorted.filter(ms => ms > 1000 / hz).length,
      ]));
    }
  }
  return { metrics, samples, cpuFramesOverBudget: budgets };
}
