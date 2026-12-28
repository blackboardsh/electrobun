import assert from "node:assert/strict";
import { test } from "node:test";
import { instrument, options, parseSample, schedule, summarize } from "./bench.mjs";

test("requires a control and bounded positive rounds", () => {
  for (const args of [[], ["--baseline", ""], ["--baseline", "HEAD", "--samples", "0"],
    ["--baseline", "HEAD", "--samples", "1.5"]]) assert.throws(() => options(args));
  assert.equal(options(["--baseline", "HEAD"]).rounds, 5);
});

test("counts scheduler entries with either callback ABI and fails closed on ambiguity", () => {
  for (const args of ["() void", "(_: ?*anyopaque) callconv(.c) void"]) {
    const source = "fn checkRpc" + args + " { return; }";
    assert.equal(instrument(source), "fn checkRpc" + args + " {\n    benchmarkTicks += 1; return; }");
    assert.throws(() => instrument(source + "\n" + source));
  }
  assert.throws(() => instrument(""));
});

test("requires full work counts and the surviving view's only timeout", () => {
  const silent = "2,0,1,6000000000,440000,3,0,1,1,8";
  assert.equal(parseSample("silent", silent).timerCallbacks, 1);
  assert.equal(parseSample("rapid32", "16000,16000,0,10,12,0,0,0,0,4").cpuNs, 12);
  for (const line of [
    silent + "\n" + silent, "2,0", "2,0,1,1,0,0,0,1,1,0", "2,0,1,1,1,0,0,0,1,0",
    "2,0,1,1,1,0,0,2,0,0", "2,0,0,1,1,0,0,1,1,0", "2,0,1,1,1,-1,0,1,1,0",
  ]) assert.throws(() => parseSample("silent", line));
  assert.throws(() => parseSample("rapid32", "500,500,0,10,12,0,0,0,0,4"));
  assert.throws(() => parseSample("burst1", "64000,63999,0,10,12,0,0,0,0,4"));
});

test("interleaves equal workloads, retains rounds and rejects missing or duplicated rows", () => {
  const jobs = schedule(2);
  assert.equal(jobs.length, 24);
  assert.deepEqual(jobs.slice(0, 4).map(j => j.side), ["baseline", "current", "current", "baseline"]);
  const counts = { burst1: 64000, burst32: 64000, rapid1: 500, rapid32: 16000, delayed: 1 };
  for (const side of ["baseline", "current"]) {
    const rows = jobs.filter(j => j.side === side).map(job => {
      const n = counts[job.scenario];
      const line = n ? [n, n, 0, 10, job.round, 0, 0, 0, 0, 4] : [2, 0, 1, 20, job.round, 0, 0, 1, 1, 4];
      return { ...job, ...parseSample(job.scenario, line.join(",")) };
    });
    assert.equal(summarize(rows, 2, side).silent.cpuNs, 1.5);
    assert.throws(() => summarize(rows.slice(1), 2, side));
    assert.throws(() => summarize([rows[1], ...rows.slice(1)], 2, side));
  }
});
