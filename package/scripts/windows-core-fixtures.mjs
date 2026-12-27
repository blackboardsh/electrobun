// These binaries run on Windows ARM, including the x64 emulation tests. Only
// compilation moves. Never choose the targets, test list or flags from a zip.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readFile, readdir, writeFile } from "node:fs/promises";
import { isAbsolute, join } from "node:path";
import { ZIG_VERSION } from "../src/shared/build-dependencies.ts";
import { assertWindowsBinaryArchitecture } from "./windows-binary-architecture.mjs";
import { CORE_ARCHITECTURE_TESTS } from "./core-architecture-coverage.mjs";

export const windowsTargets = [
  { target: "aarch64-windows-gnu", arch: "arm64" },
  { target: "x86_64-windows-gnu", arch: "x64" },
];

export function stagedWindowsPackage(env) {
  const directory = env.ELECTROBUN_WINDOWS_CORE_FIXTURES;
  const digest = env.ELECTROBUN_WINDOWS_CORE_FIXTURES_SHA256;
  // A manual publication may be validating a tag predating staging.
  if (!directory && !digest) return null;
  assert.ok(directory && isAbsolute(directory), "Require the download path for the Windows fixtures");
  assert.match(digest ?? "", /^[a-f0-9]{64}$/, "Require the manifest digest from the producing job");
  return { directory, digest };
}

export function synchronizationFixtures(targets, negativeControl = false) {
  return targets.flatMap(({ target, arch }) => ["ReleaseFast", "ReleaseSmall"].flatMap(optimize =>
    (negativeControl ? ["adapter"] : ["adapter", "core"]).map(fixture => ({
      target, arch, optimize, fixture, name: `core-sync-${target}-${optimize}-${fixture}${target === "native" ? "" : ".exe"}`,
    }))));
}

export function fixtureOrigin(cwd) {
  const commit = execFileSync("git", ["rev-parse", "HEAD"], { cwd, encoding: "utf8" }).trim();
  const run = process.env.GITHUB_RUN_ID;
  assert.match(commit, /^[a-f0-9]{40}$/);
  assert.match(run ?? "", /^[1-9]\d*$/);
  return { commit, run };
}

function sha256(bytes) {
  return createHash("sha256").update(bytes).digest("hex");
}

async function manifest(directory, origin, destination) {
  const inventory = synchronizationFixtures(windowsTargets);
  const names = inventory.map(item => item.name);
  if (destination) names.push("manifest.json");
  const entries = await readdir(directory, { withFileTypes: true });
  assert.deepEqual(entries.map(item => item.name).sort(), names.sort(), "Require the complete Windows Core package");
  assert.ok(entries.every(entry => entry.isFile()), "Only ordinary files can be Core fixtures");
  const files = [];
  for (const { name, arch } of inventory) {
    const file = join(directory, name);
    const bytes = await readFile(file);
    // Execute only isolated, verified copies. No adjacent cache, DLL or PDB
    // from the compiler belongs in the test's working directory.
    if (destination) await writeFile(join(destination, name), bytes, { flag: "wx" });
    assertWindowsBinaryArchitecture(destination ? join(destination, name) : file, arch);
    files.push({ name, bytes: bytes.length, sha256: sha256(bytes) });
  }
  return JSON.stringify({ schema: 1, ...origin, zig: ZIG_VERSION, filters: CORE_ARCHITECTURE_TESTS, files }) + "\n";
}

export async function sealWindowsFixtures(directory, origin) {
  const data = await manifest(directory, origin);
  await writeFile(join(directory, "manifest.json"), data, { flag: "wx" });
  return sha256(data);
}

export async function stageWindowsFixtures(directory, origin, digest, destination) {
  assert.match(digest ?? "", /^[a-f0-9]{64}$/, "Require the manifest digest from the producing job");
  const actual = await readFile(join(directory, "manifest.json"));
  assert.equal(sha256(actual), digest, "Unexpected Windows Core manifest digest");
  const expected = await manifest(directory, origin, destination);
  assert.ok(actual.equals(Buffer.from(expected)), "Windows Core fixtures do not match this checkout, run or inventory");
}
