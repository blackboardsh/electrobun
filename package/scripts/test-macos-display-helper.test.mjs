import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { performance } from "node:perf_hooks";
import test from "node:test";
import { runInNewContext } from "node:vm";
import { runDisplayHelper } from "./test-macos-display-helper.mjs";

// These fixtures are real owned child processes. The cleanup acknowledgement
// can only be produced after the runner writes the protocol's newline to stdin.
const cleanupHandshake = `
  let input = "";
  process.stdin.setEncoding("utf8");
  process.stdin.on("data", chunk => {
    input += chunk;
    if (!input.includes("\\n")) return;
    process.stdin.removeAllListeners("data");
    process.stdout.write(JSON.stringify({ phase: "cleaned", receivedCleanup: true }) + "\\n",
      () => process.exit(EXIT_CODE));
  });
`;

function fixture(source, options = {}) {
  return runDisplayHelper({
    command: process.execPath,
    args: ["-e", source],
    timeoutMs: 900,
    cleanupGraceMs: 300,
    ...options,
  });
}

test("ready requests cleanup and waits for the child's cleaned acknowledgement", { timeout: 5000 }, async () => {
  const result = await fixture(`
    const EXIT_CODE = 0;
    ${cleanupHandshake}
    process.stderr.write("helper diagnostic\\n");
    // Split a record across writes to exercise stream framing, not a mock parser.
    process.stdout.write('{"phase":"be');
    setTimeout(() => {
      process.stdout.write('fore","displayID":42}\\n');
      process.stdout.write(JSON.stringify({ phase: "ready", virtualDisplayID: 43 }) + "\\n");
    }, 10);
  `);
  assert.equal(result.exitCode, 0);
  assert.equal(result.signal, null);
  assert.equal(result.timedOut, false);
  assert.ok(!result.interrupted);
  assert.ok(!result.protocolError);
  assert.deepEqual(result.phases, [
    { phase: "before", displayID: 42 },
    { phase: "ready", virtualDisplayID: 43 },
    { phase: "cleaned", receivedCleanup: true },
  ]);
  assert.match(result.stderr, /helper diagnostic/);
  assert.match(result.stdout, /"receivedCleanup":true/);
});

test("helper error remains observable and its nonzero cleanup exit is preserved", { timeout: 5000 }, async () => {
  const result = await fixture(`
    const EXIT_CODE = 23;
    ${cleanupHandshake}
    process.stdout.write(JSON.stringify({ phase: "before", displayID: 42 }) + "\\n");
    process.stdout.write(JSON.stringify({ phase: "error", message: "display attachment refused" }) + "\\n");
  `);
  assert.equal(result.exitCode, 23);
  assert.equal(result.signal, null);
  assert.equal(result.timedOut, false);
  assert.ok(!result.interrupted);
  assert.deepEqual(result.phases.map(({ phase }) => phase), ["before", "error", "cleaned"]);
  assert.equal(result.phases[1].message, "display attachment refused");
  assert.equal(result.phases[2].receivedCleanup, true);
});

test("malformed JSON records protocol failure and still requests graceful cleanup", { timeout: 5000 }, async () => {
  const result = await fixture(`
    const EXIT_CODE = 0;
    ${cleanupHandshake}
    process.stdout.write(JSON.stringify({ phase: "before", displayID: 42 }) + "\\n");
    process.stdout.write("this is not JSON\\n");
  `);
  assert.ok(result.protocolError, "malformed helper output must not become a passing result");
  assert.match(String(result.protocolError), /JSON|Unexpected|invalid|parse/i);
  assert.match(result.stdout, /this is not JSON/);
  assert.equal(result.exitCode, 0, "child exit status stays independent of protocol failure");
  assert.equal(result.signal, null);
  assert.equal(result.timedOut, false);
  assert.deepEqual(result.phases.map(({ phase }) => phase), ["before", "cleaned"]);
  assert.equal(result.phases[1].receivedCleanup, true);
});

test("a helper that ignores cleanup is killed within the deadline and reaped", { timeout: 5000 }, async () => {
  const started = performance.now();
  const result = await fixture(`
    process.stdout.write(JSON.stringify({ phase: "before", pid: process.pid }) + "\\n");
    process.stdin.resume();
    process.stdin.on("data", () => {});
    setInterval(() => {}, 1000);
  `, { timeoutMs: 500, cleanupGraceMs: 100 });
  assert.equal(result.timedOut, true);
  assert.ok(!result.interrupted);
  assert.equal(result.exitCode, null);
  assert.equal(result.signal, "SIGKILL");
  assert.ok(performance.now() - started < 3000, "timeout plus cleanup grace must be bounded");
  const child = result.phases.find(({ phase }) => phase === "before");
  assert.ok(child?.pid, "the subprocess started before its deadline");
  assert.throws(() => process.kill(child.pid, 0), { code: "ESRCH" },
    "the owned helper must have exited before the runner resolves");
});

test("focused display-helper workflow selects native hosts and retains failure diagnostics without a full build", () => {
  const workflow = readFileSync(new URL("../../.github/workflows/macos-display-helper.yml", import.meta.url), "utf8");
  const selection = workflow.match(/      runners:\n([\s\S]*?)(?=\n\S)/)?.[1];
  assert.ok(selection, "manual runner selection must exist");
  assert.match(selection, /type: choice\n\s*default: both/);
  assert.deepEqual([...selection.matchAll(/^\s+- (\S+)$/gm)].map((match) => match[1]),
    ["both", "macos-arm64", "macos-intel"]);
  const matrix = workflow.match(/include: \$\{\{ fromJSON\((.+)\) \}\}/)?.[1];
  assert.ok(matrix, "matrix must derive from the manual selection");
  const arm = { runner: "macos-26", arch: "arm64" };
  const intel = { runner: "macos-15-intel", arch: "x64" };
  for (const [runners, expected] of [["both", [arm, intel]], ["macos-arm64", [arm]], ["macos-intel", [intel]]]) {
    assert.deepEqual(JSON.parse(runInNewContext(matrix, { inputs: { runners } })), expected);
  }

  const step = (name) => {
    const marker = `      - name: ${name}\n`;
    const start = workflow.indexOf(marker);
    assert.notEqual(start, -1, `workflow must contain ${name}`);
    const end = workflow.indexOf("\n      - ", start + marker.length);
    return workflow.slice(start, end === -1 ? undefined : end);
  };
  const architecture = step("Verify native runner architecture");
  assert.ok(architecture.includes('test "$(uname -m)" = "$expected_machine"'));
  assert.ok(architecture.includes('test "$(sysctl -in sysctl.proc_translated 2>/dev/null || true)" != 1'));
  const nodeGuard = architecture.match(/node -e '([^']+)'/)?.[1];
  assert.ok(nodeGuard, "the Node subprocess must also have the native target architecture");
  for (const arch of ["x64", "arm64"]) {
    assert.doesNotThrow(() => runInNewContext(nodeGuard, { process: { arch, env: { EXPECTED_ARCH: arch } } }));
    assert.throws(() => runInNewContext(nodeGuard, { process: { arch, env: { EXPECTED_ARCH: arch === "x64" ? "arm64" : "x64" } } }), /Expected native/);
  }
  assert.deepEqual([...workflow.matchAll(/^\s+run: (?!\|)(.+)$/gm)].map((match) => match[1]), [
    "node --test package/scripts/test-macos-display-helper.test.mjs",
    'node package/scripts/test-macos-display-helper.mjs --output-dir="$RUNNER_TEMP/electrobun-display-helper"',
  ], "the diagnostic must not invoke a full devkit or app build");
  assert.doesNotMatch(workflow, /\bsubmodules\s*:/, "the helper does not need submodule checkout");
  const artifact = step("Retain display helper diagnostics");
  assert.match(artifact, /if: always\(\)/);
  assert.match(artifact, /uses: actions\/upload-artifact@/);
  assert.ok(artifact.includes("path: ${{ runner.temp }}/electrobun-display-helper/**"));
  assert.ok(artifact.includes("name: display-helper-${{ matrix.arch }}"));
});
