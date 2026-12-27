import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { verifyHttpProcessExit } from "./test-windows-http-process-exit.mjs";

const success = "Windows update HTTPS worker smoke passed.";
function directory(t) {
  const path = mkdtempSync(join(tmpdir(), "http-process-exit-test-"));
  t.after(() => {
    try { rmSync(path, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 }); }
    catch (error) {
      if (!["EACCES", "EPERM", "EBUSY"].includes(error.code)) throw error;
      t.diagnostic(`Preserved locked subprocess evidence after exit: ${path}`);
    }
  });
  return path;
}

test("requires clean exits from unique executable copies and retains verified images and output", async t => {
  const output = directory(t);
  const report = await verifyHttpProcessExit(process.execPath, {
    directory: output, repetitions: 2,
    args: ["-e", `console.log(${JSON.stringify(success)}); console.error('pid=' + process.pid)`],
  });
  assert.equal(report.status, "passed");
  assert.equal(report.runs.length, 2);
  assert.notEqual(report.runs[0].output.match(/pid=(\d+)/)[1], report.runs[1].output.match(/pid=(\d+)/)[1]);
  assert.equal(new Set(report.runs.map(run => run.executable)).size, 2);
  for (const run of report.runs) {
    assert.notEqual(run.executable, report.executable);
    assert.equal(run.executableSha256, report.executableSha256);
    assert.deepEqual(readFileSync(run.executable), readFileSync(process.execPath));
  }
  assert.ok(report.runs.every(run => run.exitCode === 0 && readFileSync(run.log, "utf8").includes(success)));
});

test("a success line followed by a stuck shutdown still times out and fails", async t => {
  const output = directory(t);
  const started = Date.now();
  // macOS can spend the entire watchdog interval validating a fresh copy
  // of a universal Node binary. Use a small fixture and keep the same PID.
  const mac = process.platform === "darwin";
  const fixture = mac ? join(output, "hang.sh") : process.execPath;
  if (mac) writeFileSync(fixture, `#!/bin/sh\necho '${success}'\nexec sleep 60\n`, { mode: 0o700 });
  await assert.rejects(verifyHttpProcessExit(fixture, {
    directory: output, repetitions: 1, timeoutMs: 2000,
    args: mac ? []
      : ["-e", `console.log(${JSON.stringify(success)}); setInterval(() => {}, 1000)`],
  }), /timed out after 2000ms/);
  assert.ok(Date.now() - started < 15_000, "The external watchdog must terminate the owned process");
  assert.ok(readFileSync(join(output, "https-1.log"), "utf8").includes(success));
  const report = JSON.parse(readFileSync(join(output, "results.json"), "utf8"));
  assert.equal(report.status, "failed");
  assert.match(report.error, /timed out/);
});

test("success output cannot hide a nonzero exit, and exit zero requires manifest proof", async t => {
  for (const [script, error] of [
    [`console.log(${JSON.stringify(success)}); process.exitCode = 7`, /did not exit successfully/],
    ["console.log('no manifest validation')", /did not validate the public manifest/],
  ]) {
    await assert.rejects(verifyHttpProcessExit(process.execPath, {
      directory: directory(t), repetitions: 1, args: ["-e", script],
    }), error);
  }
});
