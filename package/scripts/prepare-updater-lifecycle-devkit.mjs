#!/usr/bin/env node

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { lstatSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve, win32 } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { isStrictSemVer } from "../src/shared/strict-semver.js";
import { verifyArchitectureDevkit } from "./verify-architecture-devkit.mjs";
import { assertWindowsBinaryArchitecture } from "./windows-binary-architecture.mjs";

const repositoryRoot = fileURLToPath(new URL("../../", import.meta.url));
const releaseRoot = "https://github.com/blackboardsh/electrobun/releases/download";
const replacements = [
  { name: "extractor.exe", project: "extractor", runtimeKey: "extractor" },
  { name: "headless-installer.exe", project: "extractor", runtimeKey: "headlessInstaller" },
  { name: "ElectrobunCore.dll", project: "core", runtimeKey: "coreLibrary" },
];
const sha256 = bytes => createHash("sha256").update(bytes).digest("hex");

async function download(url, maximumBytes, fetchImpl) {
  const response = await fetchImpl(url, { signal: AbortSignal.timeout(120_000) });
  assert.ok(response.ok, `Download failed (${response.status}): ${url}`);
  const chunks = [];
  let size = 0;
  for await (const chunk of response.body) {
    size += chunk.length;
    assert.ok(size <= maximumBytes, `Download exceeds expected size: ${url}`);
    chunks.push(chunk);
  }
  return Buffer.concat(chunks);
}

function selectArchive(index, version, arch) {
  assert.equal(index?.schemaVersion, 1, "Unsupported release index schema");
  assert.deepEqual(index.product, { name: "electrobun", version }, "Release index product differs from baseline");
  assert.deepEqual(index.devkit, { manifest: "native-devkit.json", schemaVersion: 1 }, "Unsupported release devkit schema");
  assert.deepEqual(index.abi, {
    core: { name: "electrobun-core", version: 1 }, sdk: { name: "electrobun-sdk", version: 1 },
  }, "Unsupported release ABI");
  const selected = index.platforms?.[`windows-${arch}`];
  assert.deepEqual(selected?.target, { os: "win", arch }, "Release index target differs from requested Windows architecture");
  const archive = selected.core;
  assert.equal(archive?.url, `${releaseRoot}/v${version}/electrobun-core-win-${arch}.tar.gz`, "Release archive URL must name the exact official baseline asset");
  assert.ok(Number.isSafeInteger(archive.size) && archive.size > 0 && archive.size <= 512 * 1024 * 1024, "Invalid release archive size");
  assert.match(archive.sha256, /^[a-f0-9]{64}$/, "Invalid release archive SHA-256");
  return archive;
}

// Build a disposable development overlay; never modify Hutch's managed cache or
// represent the replacement binaries as an unchanged published release.
export async function prepareUpdaterLifecycleDevkit({
  baseVersion, arch, output, root = repositoryRoot, platform = process.platform,
  env = process.env, fetchImpl = fetch, run = execFileSync,
} = {}) {
  assert.equal(platform, "win32", "Updater lifecycle overlays must be prepared on Windows");
  const packageJsonPath = join(root, "package/package.json");
  const sourceVersion = JSON.parse(readFileSync(packageJsonPath, "utf8")).version;
  baseVersion ??= sourceVersion;
  assert.ok(isStrictSemVer(baseVersion), "--base-version must be an exact release version");
  assert.ok(arch === "x64" || arch === "arm64", "--arch must be x64 or arm64");
  assert.ok(typeof output === "string" && output.length > 0, "--output must name a fresh directory");
  output = resolve(output);
  try {
    lstatSync(output);
    throw new Error("Overlay output already exists; use a fresh directory");
  } catch (error) {
    if (error.code !== "ENOENT") throw error;
  }
  assert.equal(sourceVersion, baseVersion,
    "Source package version must match the baseline; validate before bumping the release version");
  const systemRoot = env.SystemRoot ?? env.SYSTEMROOT;
  assert.ok(typeof systemRoot === "string" && win32.isAbsolute(systemRoot) && win32.parse(systemRoot).root.length > 1,
    "SystemRoot must identify an absolute Windows installation");
  const nativeTar = win32.join(systemRoot, "System32", "tar.exe");
  const built = replacements.map(({ name, project, runtimeKey }) => {
    const sourcePath = `package/src/${project}/zig-out/bin/${name}`;
    const path = join(root, sourcePath);
    assert.ok(lstatSync(path).isFile(), `Replacement must be a regular file: ${path}`);
    assertWindowsBinaryArchitecture(path, arch);
    const bytes = readFileSync(path);
    return { name, runtimeKey, sourcePath, bytes, sha256: sha256(bytes), size: bytes.length };
  });
  const gitOptions = { cwd: root, encoding: "utf8", timeout: 30_000 };
  const sourceCommit = run("git", ["rev-parse", "HEAD"], gitOptions).trim();
  assert.match(sourceCommit, /^[a-f0-9]{40}$/, "Source checkout must identify an exact commit");
  const sourceDirty = run("git", ["status", "--porcelain=v1", "--", "package/src/extractor", "package/src/core"], gitOptions).trim() !== "";
  const indexUrl = `${releaseRoot}/v${baseVersion}/electrobun-artifacts.json`;
  const indexBytes = await download(indexUrl, 1024 * 1024, fetchImpl);
  const archive = selectArchive(JSON.parse(indexBytes.toString("utf8")), baseVersion, arch);
  const archiveBytes = await download(archive.url, archive.size, fetchImpl);
  assert.equal(archiveBytes.length, archive.size, "Release archive size mismatch");
  assert.equal(sha256(archiveBytes), archive.sha256, "Release archive SHA-256 mismatch");

  const temporary = mkdtempSync(join(dirname(output), ".updater-devkit-download-"));
  let createdOutput = false;
  try {
    const archivePath = join(temporary, "core.tar.gz");
    writeFileSync(archivePath, archiveBytes);
    mkdirSync(output);
    createdOutput = true;
    run(nativeTar, ["-xzf", archivePath, "-C", output], { encoding: "utf8", timeout: 120_000 });
    const manifestPath = join(output, "native-devkit.json");
    const manifestBytes = readFileSync(manifestPath);
    const { manifest } = verifyArchitectureDevkit(output, { platform, arch, packageJsonPath });
    for (const replacement of built) {
      assert.equal(manifest.layout.runtime[replacement.runtimeKey], replacement.name, `Unexpected baseline ${replacement.runtimeKey} path`);
      const path = join(output, replacement.name);
      assert.ok(lstatSync(path).isFile(), `Baseline replacement path must be a regular file: ${path}`);
      writeFileSync(path, replacement.bytes);
    }
    verifyArchitectureDevkit(output, { platform, arch, packageJsonPath });
    assert.deepEqual(readFileSync(manifestPath), manifestBytes, "Overlay must preserve the original manifest bytes");
    const provenance = {
      schemaVersion: 1,
      kind: "mixed-development-overlay",
      description: "Published baseline dependencies with locally rebuilt Core and extractor binaries; not a published Electrobun release.",
      sourceCommit, sourceDirty, target: { os: "win", arch },
      baseline: { version: baseVersion, indexUrl, indexSha256: sha256(indexBytes), archiveUrl: archive.url, archiveSize: archive.size, archiveSha256: archive.sha256, manifestSha256: sha256(manifestBytes) },
      replacements: built.map(({ name, sourcePath, sha256, size }) => ({ path: name, sourcePath, sha256, size })),
    };
    writeFileSync(join(output, "overlay-provenance.json"), `${JSON.stringify(provenance, null, 2)}\n`);
    return { output, provenance };
  } catch (error) {
    if (createdOutput) rmSync(output, { recursive: true, force: true });
    throw error;
  } finally {
    rmSync(temporary, { recursive: true, force: true });
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const { values } = parseArgs({ options: {
      "base-version": { type: "string" }, arch: { type: "string" }, output: { type: "string" },
    } });
    const result = await prepareUpdaterLifecycleDevkit({ baseVersion: values["base-version"], arch: values.arch, output: values.output });
    console.log(`Prepared mixed development overlay for win-${values.arch}: ${result.output}`);
    console.log(JSON.stringify(result.provenance, null, 2));
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
