import assert from "node:assert/strict";

const cases = ["idle", "caret", "scroll", "full", "animation", "scaled"];

export function summarize(csv, count) {
  const metrics = {}, samples = {}, workloads = {};
  for (const row of csv.trim().split(/\r?\n/)) {
    const [name, ...cells] = row.split(",");
    assert(cases.includes(name) && cells.length === 16, "invalid scene row");
    assert(cells.every(x => /^\d+$/.test(x) && Number.isSafeInteger(Number(x))), "invalid scene number");
    const [index, w, h, sw, sh, changed, update, compose, seedCalls, seedBytes,
      calls, bytes, input, output, mapped, payload] = cells.map(Number);
    const moving = name === "animation" || name === "scaled";
    const uiChange = ["caret", "scroll", "full"].includes(name);
    const scaled = name === "scaled";
    assert.deepEqual([w,h,sw,sh], scaled ? [2560,1440,2048,1152] : [1280,720,1280,720]);
    const damageBytes = name === "caret" ? 2*18*4 : name === "scroll" ? 300*h*4 : w*h*4;
    if (uiChange) assert(input === w*h*4 || input === damageBytes, "invalid overlay copy size");
    else assert.equal(input, 0);
    assert.equal(output, name === "idle" ? 0 : w*h*4);
    assert.equal(mapped, Number(moving));
    assert.equal(payload, mapped*sw*sh*4);
    if (name === "scroll") assert(changed > 36 && changed <= 300*h);
    else assert.equal(changed, name === "caret" ? 36 : name === "full" ? w*h : 0);
    const config = {
      ui: [w,h], scene: [sw,sh], changedUiPixels: changed, uiInputBytes: input, sinkBytes: output,
      simulatedReadbacks: mapped, simulatedReadbackBytes: payload, initialAllocations: seedCalls, initialBytes: seedBytes,
    };
    workloads[name] ??= config;
    assert.deepEqual(workloads[name], config, "inconsistent scene workload");
    for (const [field, value] of Object.entries({
      update_ms: update / 1e6, composite_ms: compose / 1e6, cpu_ms: (update + compose) / 1e6,
      allocation_calls: calls, allocated_bytes: bytes,
    })) {
      const series = samples[name + "_" + field] ??= [];
      assert.equal(series.length, index, "out-of-order scene sample");
      series.push(value);
    }
  }
  for (const name of cases) assert.equal(samples[name + "_cpu_ms"]?.length, count, "missing scene samples: " + name);
  for (const [key, series] of Object.entries(samples)) {
    const sorted = series.toSorted((a,b) => a-b);
    metrics[key + "_median"] = (sorted[Math.floor((count - 1)/2)] + sorted[Math.floor(count/2)]) / 2;
    metrics[key + "_p95"] = sorted[Math.ceil(0.95 * count) - 1];
  }
  return { workloads, samples, metrics };
}
