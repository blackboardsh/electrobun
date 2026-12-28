import assert from "node:assert/strict";
import test from "node:test";
import { summarize } from "./summary.mjs";

function fixture() {
  const lines = [];
  for (const scale of [1, 2]) {
    for (const name of ["badge", "panel"]) {
      for (const i of [0, 1]) {
        lines.push([name, 1280 * scale, 720 * scale, i, 39, 1, 2, 3, 4, 500].join(","));
      }
    }
  }
  for (const name of ["typing", "scroll", "resize"]) {
    lines.push(name + ",0,1000000,20000000", name + ",1,1000000,10000000");
  }
  return lines.join("\n");
}

test("convert ns, preserve sample order and separate CPU budgets", () => {
  const { metrics, samples, cpuFramesOverBudget } = summarize(fixture(), 2);
  assert.equal(metrics.badge_1280x720_damage_ms_median, 0.000004);
  assert.equal(metrics.typing_cpu_frame_ms_median, 15);
  assert.equal(metrics.resize_cpu_frame_ms_p95, 20);
  assert.deepEqual(samples.scroll_cpu_frame_ms, [20, 10]);
  assert.deepEqual(samples.panel_2560x1440_dirty_pixels, [500, 500]);
  assert.deepEqual(cpuFramesOverBudget.typing_cpu_frame_ms, { 60: 1, 120: 2 });
});

test("reject partial, duplicate, malformed or unrecognized benchmark results", () => {
  const csv = fixture();
  assert.throws(() => summarize(csv.replace(/^typing,.+$/gm, "").replace(/\n+/g, "\n"), 2), /missing samples/);
  assert.throws(() => summarize(csv.replace("typing,1", "typing,0"), 2), /order/);
  assert.throws(() => summarize(csv.replace("typing,1", "typing,NaN"), 2), /numeric/);
  assert.throws(() => summarize(csv.replace("typing", "unknown"), 2), /invalid sample/);
});
