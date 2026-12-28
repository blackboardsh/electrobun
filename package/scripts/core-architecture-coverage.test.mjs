import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { mkdtemp, readdir, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { ZIG_VERSION } from "../src/shared/build-dependencies.ts";
import { assertCoreArchitectureResults, coreArchitectureFilterArgs, CORE_ARCHITECTURE_TESTS } from "./core-architecture-coverage.mjs";
import { coreTestsCompleted, parseSynchronizationOptions, runSynchronizationProcess, synchronizationTargets } from "./core-synchronization-stress.mjs";

const coreSource = readFileSync(new URL("../src/core/main.zig", import.meta.url), "utf8");
const passingLines = CORE_ARCHITECTURE_TESTS.map((name, index) => `${index + 1}/10 main.test.${name}...OK`);
const passingOutput = `${passingLines.join("\n")}\nAll 10 tests passed.\n`;

test("architecture filters select exactly the ten Core tests without modifying assertions", () => {
  assert.equal(CORE_ARCHITECTURE_TESTS.length, 10);
  assert.equal(new Set(CORE_ARCHITECTURE_TESTS).size, 10);
  assert.deepEqual(coreArchitectureFilterArgs(coreSource), CORE_ARCHITECTURE_TESTS.flatMap(name => ["--test-filter", name]));
});

test("architecture selection fails on renamed, duplicated or substring-overlapping tests", () => {
  const name = CORE_ARCHITECTURE_TESTS[0];
  assert.throws(() => coreArchitectureFilterArgs(coreSource.replace(`test "${name}"`, 'test "renamed"')), /exactly once/);
  assert.throws(() => coreArchitectureFilterArgs(`${coreSource}\ntest "${name}" {}`), /exactly once/);
  assert.throws(() => coreArchitectureFilterArgs(`${coreSource}\ntest "${name} unexpected extension" {}`), /unexpected test/);
  assert.throws(() => coreArchitectureFilterArgs(""), /exactly once/);
});

test("architecture results accept all exact tests in Zig's source order and both complete summaries", () => {
  assert.doesNotThrow(() => assertCoreArchitectureResults(passingOutput));
  assert.doesNotThrow(() => assertCoreArchitectureResults(passingOutput.replaceAll("\n", "\r\n")));
  assert.doesNotThrow(() => assertCoreArchitectureResults(passingOutput.replace("All 10 tests passed.", "10 passed; 0 skipped; 0 failed.")));
});

test("both Windows targets require the imported login declarations test after all ten Core tests", () => {
  const output = [
    ...passingLines.map(line => line.replace("/10 ", "/11 ")),
    "11/11 login_windows.test_0...OK",
    "All 11 tests passed.",
    "",
  ].join("\n");
  assert.throws(() => assertCoreArchitectureResults(output, "native"));
  for (const target of ["aarch64-windows-gnu", "x86_64-windows-gnu"]) {
    assert.doesNotThrow(() => assertCoreArchitectureResults(output, target));
    assert.doesNotThrow(() => assertCoreArchitectureResults(output.replaceAll("\n", "\r\n"), target));
    for (const invalid of [
      passingOutput,
      output.replace("login_windows.test_0", "login_windows.test_1"),
      output.replace("login_windows.test_0", "another_module.test_0"),
      output.replace("test_0...OK", "test_0...SKIP"),
      output.replace("test_0...OK", "test_0...FAIL"),
      output.replace("11/11 login_windows.test_0...OK\n", ""),
      output.replace("11/11 login_windows.test_0...OK", "11/11 login_windows.test_0...OK\n11/11 login_windows.test_0...OK"),
      output.replace(CORE_ARCHITECTURE_TESTS[1], CORE_ARCHITECTURE_TESTS[0]),
      output + "unexpected error\n",
    ]) assert.throws(() => assertCoreArchitectureResults(invalid, target));
  }
});

test("a passing summary cannot conceal missing, duplicated, unexpected or reordered test results", () => {
  for (const output of [
    "All 10 tests passed.\n",
    passingOutput.replace(`${passingLines[0]}\n`, ""),
    passingOutput.replace(passingLines[1], passingLines[0]),
    passingOutput.replace(CORE_ARCHITECTURE_TESTS[0], "unrelated behavior"),
    passingOutput.replace("1/10", "1/11"),
    `${passingLines[0]}\n${passingOutput}`,
    `${[passingLines[1], passingLines[0], ...passingLines.slice(2)].join("\n")}\nAll 10 tests passed.\n`,
  ]) assert.throws(() => assertCoreArchitectureResults(output), undefined, output);
});

test("architecture results reject skips, failures, incomplete execution and errors after the summary", () => {
  for (const output of [
    passingOutput.replace("...OK", "...SKIP"),
    passingOutput.replace("...OK", "...FAIL (UnexpectedResult)"),
    passingOutput.replace("All 10 tests passed.", "9 passed; 1 skipped; 0 failed."),
    passingOutput.replace("All 10 tests passed.", "9 passed; 0 skipped; 1 failed."),
    passingLines.join("\n"),
    `${passingOutput}error: leaked memory\n`,
  ]) assert.throws(() => assertCoreArchitectureResults(output), undefined, output);
});

test("full coverage keeps its existing defaults and permits diagnostic overrides", () => {
  assert.deepEqual(parseSynchronizationOptions([], "win32"), {
    repetitions: 100, coreRepetitions: 5, timeoutMs: 20_000, coreTimeoutMs: 120_000, compileTimeoutMs: 240_000,
  });
  assert.equal(parseSynchronizationOptions([], "darwin").repetitions, 10);
  const full = parseSynchronizationOptions(["--target", "native", "--repetitions", "2", "--core-repetitions", "1", "--negative-control"], "win32");
  assert.equal(full.target, "native");
  assert.equal(full.repetitions, 2);
  assert.equal(full.coreRepetitions, 1);
  assert.equal(full.negativeControl, true);
  assert.equal(coreTestsCompleted("All 50 tests passed.\n"), true);
  assert.equal(coreTestsCompleted("49 passed; 1 skipped; 0 failed.\n"), true);
});

test("architecture mode preserves stress pressure, watchdogs and both Windows ARM target architectures", () => {
  const architecture = parseSynchronizationOptions(["--zig", "/pinned/zig", "--architecture", "--output-dir", "/evidence"], "win32");
  assert.deepEqual(architecture, {
    ...parseSynchronizationOptions([], "win32"), architecture: true, zig: "/pinned/zig", outputDirectory: "/evidence",
  });
  for (const processArch of ["arm64", "x64"]) {
    assert.deepEqual(synchronizationTargets({
      platform: "win32", processArch, machine: "arm64", env: {}, target: architecture.target,
      queryWindowsArchitecture: () => "arm64",
    }), [
      { target: "aarch64-windows-gnu", arch: "arm64" },
      { target: "x86_64-windows-gnu", arch: "x64" },
    ]);
  }
});

test("architecture mode rejects options that narrow its fixtures, targets, repetitions or watchdogs", () => {
  for (const override of [
    ["--negative-control"], ["--target", "native"], ["--repetitions", "1"], ["--core-repetitions", "1"],
    ["--timeout-ms", "60000"], ["--core-timeout-ms", "60000"], ["--compile-timeout-ms", "60000"],
  ]) {
    assert.throws(() => parseSynchronizationOptions(["--architecture", ...override], "win32"), /Architecture coverage/);
    assert.throws(() => parseSynchronizationOptions([...override, "--architecture"], "win32"), /Architecture coverage/);
  }
  assert.throws(() => parseSynchronizationOptions(["--architecture", "--architecture"]), /Duplicate/);
});

test("unknown, incomplete and invalid numeric options fail closed", () => {
  for (const args of [["--unknown"], ["--zig"], ["--repetitions", "0"], ["--repetitions", "NaN"], ["--repetitions", "1.5"]]) {
    assert.throws(() => parseSynchronizationOptions(args));
  }
});

test("native stress builds use a stable Core directory and run freshly installed fixtures every time", {
  skip: process.platform === "win32",
}, async t => {
  const directory = await mkdtemp(join(tmpdir(), "core stress "));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const zig = join(directory, "mock-zig");
  await writeFile(zig, `#!/bin/sh
set -e
if [ "$1" = version ]; then echo "${ZIG_VERSION}"; exit 0; fi
if [ "$1" != build ]; then echo "$@" >&2; exit 42; fi
test "$#" = 7 && test "$4" = --prefix && test "$6 $7" = "--summary all" || exit 43
test -z "$DESTDIR" && test -d "$5" || exit 44
echo "$2 $3"
pwd -P
if [ "$MOCK_SKIP_INSTALL" = yes ]; then exit 0; fi
if [ "$MOCK_SLOW_BUILD" = yes ]; then
  (sleep 2; echo "compiler outlived deadline" >&2) &
  wait
  exit 1
fi
case "$2" in
  sync-adapter) fixture=adapter; summary="PASS: contention=8000000 broadcast=4 idle-queue=1000";;
  sync-core) fixture=core; summary="All 50 tests passed.";;
  *) exit 45;;
esac
printf '#!/bin/sh\\necho "$0" >> executions\\necho "%s" >&2\\n' "$summary" > "$5/$fixture"
chmod +x "$5/$fixture"
`, { mode: 0o755 });
  const runner = fileURLToPath(new URL("./core-synchronization-stress.mjs", import.meta.url));
  const invoke = (args = [], env = {}) => {
    const result = spawnSync(process.execPath, [runner, "--zig", zig, "--output-dir", directory, ...args], {
      encoding: "utf8", timeout: 20_000, env: { ...process.env, CI: undefined, DESTDIR: "/unused", ...env },
    });
    assert.ifError(result.error);
    const report = JSON.parse(readFileSync(join(directory, "results.json"), "utf8"));
    assert.equal(result.status, report.status === "passed" ? 0 : 1, result.stderr);
    return report;
  };
  const executions = [];
  for (let pass = 0; pass < 2; pass++) {
    const report = invoke();
    assert.equal(report.status, "passed", report.error);
    assert.deepEqual(report.builds.map(({ optimize, fixture }) => [optimize, fixture]), [
      ["ReleaseFast", "adapter"], ["ReleaseFast", "core"], ["ReleaseSmall", "adapter"], ["ReleaseSmall", "core"],
    ]);
    assert.equal(report.runs.length, 30);
    for (const build of report.builds) {
      const { fixture, optimize, stdout } = build;
      const [args, cwd] = stdout.trim().split("\n");
      assert.equal(args, `sync-${fixture} -Doptimize=${optimize}`);
      assert.equal(cwd, fileURLToPath(new URL("../src/core", import.meta.url)));
      const path = join(directory, `core-sync-native-${optimize}-${fixture}`);
      executions.push(...Array(fixture === "adapter" ? 10 : 5).fill(path));
    }
  }
  const missing = invoke([], { MOCK_SKIP_INSTALL: "yes" });
  assert.match(missing.error, /ENOENT/);
  assert.equal(missing.runs.length, 0);
  const timeout = invoke(["--compile-timeout-ms", "500"], { MOCK_SLOW_BUILD: "yes" });
  assert.equal(timeout.builds[0].timedOut, true);
  assert.doesNotMatch(timeout.builds[0].stderr, /compiler outlived deadline/);
  assert.equal(timeout.runs.length, 0);
  assert.deepEqual(readFileSync(join(directory, "executions"), "utf8").trim().split("\n"), executions);
  assert.ok(!(await readdir(directory)).some(name => name.startsWith(".sync-build-")));
  assert.match(invoke([], { CI: "true" }).builds[0].stderr, /^build-exe .*\/src\/core\/synchronization\.zig/);
  assert.match(invoke(["--architecture"]).builds[0].stderr, /^build-exe .*\/src\/core\/synchronization\.zig/);
  assert.match(invoke(["--negative-control"]).builds[0].stderr, /^build-exe .*original-synchronization\.zig/);
});

const terminationSignals = ["SIGINT", "SIGTERM", "SIGHUP"];

test("interrupting native stress builds reaches the compiler group and preserves the runner's signal", {
  skip: process.platform === "win32",
}, async t => {
  const directory = await mkdtemp(join(tmpdir(), "core-interrupt-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const zig = join(directory, "mock-zig.cjs");
  // Only the runner receives the initial signal. The compiler and its worker
  // both need the forwarded signal. Simulate an unresponsive worker on HUP.
  await writeFile(zig, `#!/usr/bin/env node
const { appendFileSync } = require("node:fs");
const { fork } = require("node:child_process");
const { TEST_SIGNAL, RECEIPTS } = process.env;
const role = process.argv[2];
if (role === "version") { console.log("${ZIG_VERSION}"); process.exit(0); }
setTimeout(() => { appendFileSync(RECEIPTS, "overdue\\n"); process.exit(2); }, 5_000);
const interrupted = new Promise(resolve => process.on(TEST_SIGNAL, () => {
  appendFileSync(RECEIPTS, role + "\\n");
  resolve();
}));
if (role === "worker") {
  if (TEST_SIGNAL !== "SIGHUP") interrupted.then(() => process.exit(0));
  process.send("ready");
} else {
  const runner = process.ppid;
  const worker = fork(__filename, ["worker"]);
  worker.once("message", () => {
    if (runner > 1 && process.ppid === runner) process.kill(runner, TEST_SIGNAL);
  });
  worker.once("exit", () => interrupted.then(() => process.exit(0)));
}
`, { mode: 0o755 });
  const runner = fileURLToPath(new URL("./core-synchronization-stress.mjs", import.meta.url));
  for (const signal of terminationSignals) {
    const receipts = join(directory, signal);
    const result = spawnSync(process.execPath, [runner, "--zig", zig, "--output-dir", directory], {
      encoding: "utf8", timeout: 10_000, killSignal: "SIGKILL",
      env: { ...process.env, CI: undefined, TEST_SIGNAL: signal, RECEIPTS: receipts },
    });
    assert.ifError(result.error);
    assert.equal(result.signal, signal, result.stderr);
    assert.deepEqual(readFileSync(receipts, "utf8").trim().split("\n").sort(), ["build", "worker"]);
    const report = JSON.parse(readFileSync(join(directory, "results.json"), "utf8"));
    assert.equal(report.status, "failed");
    assert.equal(report.error, `Native build interrupted by ${signal}`);
    assert.equal(report.runs.length, 0);
    assert.ok(!(await readdir(directory)).some(name => name.startsWith(".sync-build-")));
  }
});

test("native build signal listeners are removed on close and spawn errors", {
  skip: process.platform === "win32",
}, async () => {
  const listeners = () => terminationSignals.map(signal => process.listeners(signal));
  const before = listeners();
  const run = command => runSynchronizationProcess(command, ["-e", ""], tmpdir(), 10_000, { nativeBuild: true });
  assert.equal((await run(process.execPath)).code, 0);
  assert.deepEqual(listeners(), before);
  await assert.rejects(run(join(tmpdir(), "missing-zig", "zig")), { code: "ENOENT" });
  assert.deepEqual(listeners(), before);
});
