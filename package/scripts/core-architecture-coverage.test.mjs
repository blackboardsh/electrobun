import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { assertCoreArchitectureResults, coreArchitectureFilterArgs, CORE_ARCHITECTURE_TESTS } from "./core-architecture-coverage.mjs";
import { coreTestsCompleted, parseSynchronizationOptions, synchronizationTargets } from "./core-synchronization-stress.mjs";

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
