import test from "node:test";
import assert from "node:assert/strict";
import { sampleCount, summarize } from "./bench.mjs";

test("binding samples accept only whole positive decimal counts", () => {
  for (const value of ["1", "10", "100"]) assert.equal(sampleCount(value), Number(value));
  for (const value of ["", "0", "-1", "2.5", "2e1", "0x10", "101"]) assert.throws(() => sampleCount(value));
});

test("binding medians preserve alternating pairs and use within-pair ratios", () => {
  const { pairs, metrics } = summarize("0,100000,1000000,500000\r\n1,100000,3000000,3000000\r\n", 2);
  assert.deepEqual(pairs.map(p => p.first), ["owned", "temporary"]);
  assert.deepEqual(metrics, { owned_ns_per_batch: 20, temporary_ns_per_batch: 17.5, temporary_to_owned_ratio: 0.75 });
});

test("binding parser rejects missing, duplicate, miscounted and invalid timings", () => {
  const first = "0,100000,1000,500";
  assert.throws(() => summarize(first, 2));
  assert.throws(() => summarize(first + "\n" + first, 2));
  for (const row of ["0,100,1000,500", "0,100000,0,500", "0,100000,NaN,10", "0,100000,1,2,3"]) {
    assert.throws(() => summarize(row, 1));
  }
});
