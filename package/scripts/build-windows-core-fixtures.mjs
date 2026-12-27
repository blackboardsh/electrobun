// Compile the exact Windows ARM64 and emulated x64 fixtures for one CI run.
// The producer does not report test success. All executions stay on ARM64.
import assert from "node:assert/strict";
import { appendFile, copyFile, mkdir, mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { ZIG_VERSION } from "../src/shared/build-dependencies.ts";
import { coreArchitectureFilterArgs } from "./core-architecture-coverage.mjs";
import { parseSynchronizationOptions, runSynchronizationProcess, synchronizationBuildArgs } from "./core-synchronization-stress.mjs";
import { fixtureOrigin, sealWindowsFixtures, synchronizationFixtures, windowsTargets } from "./windows-core-fixtures.mjs";

assert.equal(process.argv.length, 3, "Expected an empty destination path");
const output = resolve(process.argv[2]);
const origin = fixtureOrigin(import.meta.dirname);
const filters = coreArchitectureFilterArgs(await readFile(new URL("../src/core/main.zig", import.meta.url), "utf8"));
const zig = process.env.ZIG_BINARY || "zig";
const { compileTimeoutMs } = parseSynchronizationOptions(["--architecture"], "win32");
const scratch = await mkdtemp(join(tmpdir(), "eb-windows-core-build-"));
try {
  await mkdir(output);
  const version = await runSynchronizationProcess(zig, ["version"], scratch, 10_000);
  assert.equal(version.code, 0, version.stderr);
  assert.equal(version.stdout.trim(), ZIG_VERSION);
  for (const item of synchronizationFixtures(windowsTargets)) {
    const file = join(scratch, item.name);
    const result = await runSynchronizationProcess(zig,
      synchronizationBuildArgs(item, scratch, file, filters), scratch, compileTimeoutMs);
    console.log(item.name, result.elapsedMs, "ms");
    assert.ok(!result.timedOut && result.code === 0, result.stderr || JSON.stringify(result));
    await copyFile(file, join(output, item.name));
  }
  const digest = await sealWindowsFixtures(output, origin);
  console.log("Windows Core manifest", digest);
  const attempt = process.env.GITHUB_RUN_ATTEMPT;
  assert.match(attempt ?? "", /^[1-9]\d*$/);
  await appendFile(process.env.GITHUB_OUTPUT, `manifest=${digest}\nartifact=windows-core-${attempt}\n`);
} finally {
  await rm(scratch, { recursive: true, force: true });
}
