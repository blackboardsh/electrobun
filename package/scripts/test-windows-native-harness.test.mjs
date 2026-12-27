import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { runInNewContext } from "node:vm";
import { BUN_VERSION } from "../src/shared/bun-version.ts";
import { parseHutchPragma } from "./verify-release-toolchain.mjs";
import { nativeHarnessTests, runWindowsNativeHarness } from "./test-windows-native-harness.mjs";

const hutchVersion = parseHutchPragma(readFileSync(new URL("../hutch.config.ts", import.meta.url), "utf8")).hutch;

function fixture(overrides = {}) {
  const calls = [], records = [];
  const options = {
    expectedArch: "arm64", platform: "win32", arch: "arm64",
    environment: { HUTCH_BINARY: "pinned-hutch.exe", HUTCH_RUNTIME: "cottontail" },
    record(name, output) { records.push({ name, output }); },
    spawn(command, args, spawnOptions) {
      calls.push({ command, args, options: spawnOptions });
      const stdout = args[0] === "--version" ? hutchVersion
        : args[0] === "-p" ? JSON.stringify({ platform: "win32", arch: "arm64", bun: BUN_VERSION })
        : "PASS: 3781 cases\nPASS: 288000 owner-scoped menu allocations\n";
      return { status: 0, stdout, stderr: "" };
    },
    ...overrides,
  };
  return { calls, records, options };
}

test("diagnostic uses repository pins and the full suite's exact native harness files", () => {
  const { calls, records, options } = fixture();
  runWindowsNativeHarness(options);
  assert.equal(calls.length, 3);
  assert.equal(calls[0].command, "pinned-hutch.exe");
  assert.deepEqual(calls[0].args, ["--version"]);
  assert.equal(calls[1].command, "pinned-hutch.exe");
  assert.equal(calls[1].args[0], "-p");
  const identity = JSON.parse(runInNewContext(calls[1].args[1], {
    process: { platform: "win32", arch: "arm64", versions: { bun: BUN_VERSION } },
  }));
  assert.deepEqual(identity, { platform: "win32", arch: "arm64", bun: BUN_VERSION });
  assert.equal(calls[2].command, process.execPath);
  assert.deepEqual(calls[2].args, ["scripts/run-bun-test.js",
    "src/shared/native-cpp-harness.test.ts", "src/shared/cef-response-filter.test.ts", "src/shared/menu-commands.test.ts",
    "src/shared/ui-ime.test.ts", "src/shared/windows-save-as.test.ts", "src/shared/windows-secret.test.ts",
    "src/shared/windows-power.test.ts", "src/shared/windows-tray.test.ts"]);
  assert.equal(nativeHarnessTests.length, 8);
  for (const call of calls) {
    assert.equal(call.options.env.HUTCH_RUNTIME, "bun");
    assert.equal(call.options.env.HUTCH_NO_UPDATE_CHECK, "1");
    assert.ok(call.options.cwd.endsWith("/package") || call.options.cwd.endsWith("\\package"));
    assert.ok(call.options.timeout > 0 && call.options.timeout <= 600_000);
    assert.equal(call.options.windowsHide, true);
  }
  assert.match(records.at(-1).output, /PASS: 288000/);
});

test("wrong host or emulated Node fails before any test or bootstrap process starts", () => {
  for (const mismatch of [{ platform: "darwin" }, { arch: "x64" }, { expectedArch: "ia32" }, { expectedArch: undefined }]) {
    const { calls, options } = fixture(mismatch);
    assert.throws(() => runWindowsNativeHarness(options), /Expected native Windows/);
    assert.equal(calls.length, 0);
  }
});

test("wrong Hutch pin or Bun identity cannot launch native tests", () => {
  for (const identity of [
    { platform: "win32", arch: "x64", bun: BUN_VERSION },
    { platform: "linux", arch: "arm64", bun: BUN_VERSION },
    { platform: "win32", arch: "arm64", bun: "0.0.0" },
    { platform: "win32", arch: "arm64", bun: BUN_VERSION, cottontail: "0.0.0" },
  ]) {
    let calls = 0;
    const { options } = fixture({ spawn(_command, args) {
      calls++;
      return { status: 0, stdout: args[0] === "--version" ? hutchVersion : JSON.stringify(identity) };
    } });
    assert.throws(() => runWindowsNativeHarness(options), /Expected native Windows.*Bun/);
    assert.equal(calls, 2);
  }
  let calls = 0;
  const { options } = fixture({ spawn() { calls++; return { status: 0, stdout: "0.0.0" }; } });
  assert.throws(() => runWindowsNativeHarness(options), /Expected Hutch/);
  assert.equal(calls, 1);
});

test("failed native tests and timeouts preserve diagnostics and remain failures", () => {
  for (const failure of [
    { status: 1, stdout: "native PASS before later failure\n", stderr: "compile failed\n" },
    { status: null, stdout: "partial output\n", error: Object.assign(new Error("timed out"), { code: "ETIMEDOUT" }) },
  ]) {
    const { records, options } = fixture();
    const successfulSpawn = options.spawn;
    options.spawn = (command, args, spawnOptions) => args[0] === "scripts/run-bun-test.js"
      ? failure : successfulSpawn(command, args, spawnOptions);
    assert.throws(() => runWindowsNativeHarness(options), /native-cpp-tests failed/);
    assert.match(records.at(-1).output, /compile failed|timed out/);
  }
});

test("manual workflow selects both native Windows hosts and needs no SDK build or installation", () => {
  const workflow = readFileSync(new URL("../../.github/workflows/windows-native-harness.yml", import.meta.url), "utf8");
  const matrix = workflow.match(/include: \$\{\{ fromJSON\((.+)\) \}\}/)?.[1];
  assert.ok(matrix);
  const x64 = { runner: "windows-2025", arch: "x64" };
  const arm64 = { runner: "windows-11-arm", arch: "arm64" };
  for (const [runners, expected] of [["both", [x64, arm64]], ["windows-x64", [x64]], ["windows-arm64", [arm64]]]) {
    assert.deepEqual(JSON.parse(runInNewContext(matrix, { inputs: { runners } })), expected);
  }
  assert.match(workflow, /fail-fast: false/);
  assert.match(workflow, /architecture: \$\{\{ matrix.arch \}\}/);
  assert.match(workflow, /RuntimeInformation\]::OSArchitecture/);
  assert.match(workflow, /\$actual -ne \$env:EXPECTED_ARCH/);
  assert.match(workflow, /uses: \.\/\.github\/actions\/install-hutch\n\s+with:\n\s+channel: canary/);
  assert.deepEqual([...workflow.matchAll(/^\s+run: (?!\|)(.+)$/gm)].map(match => match[1]), [
    "node --test package/scripts/test-windows-native-harness.test.mjs package/scripts/windows-msvc-environment.test.mjs",
    "node --test package/scripts/windows-signing-batches.test.mjs package/scripts/windows-signing-test.test.mjs",
    "node scripts/test-windows-native-harness.mjs",
    "node scripts/test-windows-ui-native.js",
  ]);
  assert.doesNotMatch(workflow, /submodules:|actions\/cache@|npm (?:ci|install)|build\.ts|dev:matrix|setup-zig|msvc-dev-cmd/);
  assert.match(workflow, /name: Retain native harness diagnostics\n\s+if: always\(\)/);
  assert.match(workflow, /path: \$\{\{ runner.temp \}\}\/electrobun-native-harness\/\*\*/);
});

test("the diagnostic installs a temporary test certificate only with both signing opt-ins", () => {
  const workflow = readFileSync(new URL("../../.github/workflows/windows-native-harness.yml", import.meta.url), "utf8");
  const guard = workflow.match(/name: Test Windows signing certificate lifecycle\n\s+if: (.+)/)?.[1];
  assert.ok(guard);
  for (const signing of [false, true]) {
    for (const enabled of ["", "0", "1"]) {
      const allowed = runInNewContext(guard, { inputs: { signing }, vars: { ELECTROBUN_WINDOWS_SIGNING_TESTS: enabled } });
      assert.equal(allowed, signing && enabled === "1");
    }
  }
});
