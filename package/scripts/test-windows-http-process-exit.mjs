import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { copyFileSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { runNativeSdkCommand } from "./test-native-sdk-architecture.mjs";
import { assertWindowsBinaryArchitecture } from "./windows-binary-architecture.mjs";

const success = "Windows update HTTPS worker smoke passed.";

// A success line precedes Zig runtime teardown. Require the process and its
// pipes to exit under a separate watchdog, including when x64 runs on ARM64.
export async function verifyHttpProcessExit(executable, {
  directory, repetitions = 10, timeoutMs = 45_000,
  args = ["--update-http-https-smoke"], targetArch = "x64",
} = {}) {
  assert.ok(Number.isSafeInteger(repetitions) && repetitions > 0 && repetitions <= 10);
  assert.ok(Number.isSafeInteger(timeoutMs) && timeoutMs > 0);
  executable = resolve(executable);
  directory = resolve(directory);
  mkdirSync(directory, { recursive: true });
  const report = {
    schemaVersion: 1, status: "running", executable,
    executableSha256: createHash("sha256").update(readFileSync(executable)).digest("hex"),
    host: { platform: process.platform, arch: process.arch }, targetArch,
    repetitions, timeoutMs, runs: [],
  };
  const save = () => writeFileSync(join(directory, "results.json"), `${JSON.stringify(report, null, 2)}\n`);
  save();
  try {
    for (let index = 0; index < repetitions; index++) {
      const log = join(directory, `https-${index + 1}.log`);
      // Real update helpers have a unique executable name. Reusing one image
      // path can miss a cold-image failure in Windows x64-on-ARM translation.
      const copiedExecutable = join(directory, `update-http-${index + 1}-${randomUUID()}.exe`);
      copyFileSync(executable, copiedExecutable);
      const copiedSha256 = createHash("sha256").update(readFileSync(copiedExecutable)).digest("hex");
      assert.equal(copiedSha256, report.executableSha256, "Copied HTTPS fixture differs from the built binary");
      const run = {
        iteration: index + 1, log, executable: copiedExecutable, executableSha256: copiedSha256,
        startedAt: new Date().toISOString(),
      };
      report.runs.push(run);
      save();
      const result = await runNativeSdkCommand(copiedExecutable, args, {
        cwd: directory, env: process.env, log, timeoutMs,
      });
      Object.assign(run, result);
      save();
      assert.equal(result.exitCode, 0, `HTTPS process ${index + 1} did not exit successfully; see ${log}`);
      assert.ok(result.output.includes(success), `HTTPS process ${index + 1} did not validate the public manifest; see ${log}`);
      // Keep the exact image as evidence. Translation/antivirus may retain it
      // after process exit; deleting it here must not define HTTP success.
    }
    report.status = "passed";
    return report;
  } catch (error) {
    report.status = "failed";
    report.error = error.message;
    throw error;
  } finally {
    save();
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    assert.equal(process.platform, "win32", "The emulation smoke requires Windows");
    assert.equal(process.arch, "arm64", "The emulation smoke requires a native ARM64 runner");
    const { values } = parseArgs({ options: {
      executable: { type: "string" }, output: { type: "string" },
    } });
    assert.ok(values.executable && values.output, "--executable and --output are required");
    assertWindowsBinaryArchitecture(values.executable, "x64");
    const report = await verifyHttpProcessExit(values.executable, { directory: values.output });
    console.log(`Verified ${report.runs.length} unique-path x64 HTTPS process exits on Windows ARM64; ${values.output}`);
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
