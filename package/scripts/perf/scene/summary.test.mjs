import assert from "node:assert/strict";
import test from "node:test";
import { summarize } from "./summary.mjs";

function fixture() {
  const rows = [];
  for (const name of ["idle", "caret", "scroll", "full", "animation", "scaled"]) {
    const moving = name === "animation" || name === "scaled";
    const [w,h,sw,sh] = name === "scaled" ? [2560,1440,2048,1152] : [1280,720,1280,720];
    const changed = { caret: 36, scroll: 7200, full: w*h }[name] ?? 0;
    for (const index of [0,1]) rows.push([
      name, index, w,h,sw,sh, changed, changed ? 500000 : 0, (index+1)*1000000,
      2, w*h*8, 0, 0, changed ? w*h*4 : 0, name === "idle" ? 0 : w*h*4,
      Number(moving), moving ? sw*sh*4 : 0,
    ]);
  }
  return rows;
}
const parse = rows => summarize(rows.map(row => row.join(",")).join("\r\n"), 2);

test("scene summaries keep CPU stages, retained allocation and modeled input distinct", () => {
  const { metrics, samples, workloads } = parse(fixture());
  assert.deepEqual(samples.caret_cpu_ms, [1.5, 2.5]);
  assert.equal(metrics.caret_cpu_ms_median, 2);
  assert.equal(metrics.caret_composite_ms_p95, 2);
  assert.equal(workloads.caret.initialBytes, 1280*720*8);
  assert.equal(workloads.caret.simulatedReadbacks, 0);
  assert.equal(workloads.idle.sinkBytes, 0);
  assert.equal(workloads.animation.uiInputBytes, 0);
  assert.equal(workloads.scaled.simulatedReadbackBytes, 2048*1152*4);
  assert.equal(workloads.scaled.sinkBytes, 2560*1440*4);
});

test("scene summaries accept exact partial coverage without discounting the full sink", () => {
  const rows = fixture();
  for (const row of rows) {
    if (row[0] === "caret") row[13] = 144;
    if (row[0] === "scroll") row[13] = 300*720*4;
  }
  const { workloads } = parse(rows);
  assert.equal(workloads.caret.uiInputBytes, 144);
  assert.equal(workloads.scroll.uiInputBytes, 864000);
  assert.equal(workloads.caret.sinkBytes, 1280*720*4);
  rows[2][13]--;
  assert.throws(() => parse(rows), /invalid overlay copy size/);
});

test("scene summaries reject missing, duplicated or misclassified frames", () => {
  assert.throws(() => parse(fixture().slice(1)), /out-of-order/);
  assert.throws(() => parse(fixture().slice(0,-1)), /missing scene/);
  for (const [row, column, value] of [
    [0, 14, 1], [1, 1, 0], [2, 6, 0], [4, 7, "NaN"], [6, 6, 36],
    [8, 15, 0], [10, 4, 2560], [10, 16, 2560*1440*4],
  ]) {
    const rows = fixture();
    rows[row][column] = value;
    assert.throws(() => parse(rows));
  }
});
