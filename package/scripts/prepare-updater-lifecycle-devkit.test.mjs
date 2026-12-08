import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { prepareUpdaterLifecycleDevkit } from "./prepare-updater-lifecycle-devkit.mjs";

const version = "2.0.9-beta.23";
const digest = bytes => createHash("sha256").update(bytes).digest("hex");

function pe(arch, marker = 0) {
  const bytes = Buffer.alloc(256, marker);
  bytes.writeUInt16LE(0x5a4d, 0);
  bytes.writeUInt32LE(128, 0x3c);
  bytes.writeUInt32LE(0x4550, 128);
  bytes.writeUInt16LE(arch === "arm64" ? 0xaa64 : 0x8664, 132);
  return bytes;
}

function fixture(t, arch = "x64", sourceVersion = version) {
  const releaseRoot = `https://github.com/blackboardsh/electrobun/releases/download/v${sourceVersion}`;
  const directory = mkdtempSync(join(tmpdir(), "updater-devkit-overlay-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const root = join(directory, "source");
  const baseline = join(directory, "baseline");
  const output = join(directory, "overlay");
  function write(path, contents) {
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, contents);
  }
  write(join(root, "package/package.json"), JSON.stringify({ version: sourceVersion }));
  const manifest = JSON.parse(readFileSync(new URL("./fixtures/native-devkit.macos-arm64.json", import.meta.url), "utf8"));
  manifest.product.version = sourceVersion;
  manifest.target = { os: "win", arch };
  for (const [key, value] of Object.entries(manifest.layout.runtime)) {
    if (["main", "preloadFull", "preloadSandboxed"].includes(key)) {
      write(join(baseline, value), "// baseline runtime");
      continue;
    }
    const windowsPath = path => path.endsWith(".dylib") ? path.replace(/\.dylib$/, ".dll") : `${path}.exe`;
    const paths = key === "coreLibrary" ? ["ElectrobunCore.dll"] : [value].flat().map(windowsPath);
    manifest.layout.runtime[key] = Array.isArray(value) ? paths : paths[0];
    for (const path of paths) write(join(baseline, path), pe(arch));
  }
  const sdk = manifest.layout.sdks;
  for (const path of [...Object.values(sdk).map(value => value.root), sdk.javascript.preload, sdk.odin.collection]) {
    mkdirSync(join(baseline, path), { recursive: true });
  }
  for (const path of [sdk.javascript.main, sdk.javascript.browser, sdk.javascript.config,
    ...Object.values(sdk.javascript.exports), sdk.zig.entrypoint, sdk.go.manifest, sdk.rust.manifest, sdk.odin.entrypoint,
    `${sdk.go.root}/electrobun.go`, `${sdk.rust.root}/electrobun.rs`]) write(join(baseline, path), "baseline SDK");
  write(join(baseline, sdk.go.manifest), "module electrobun\n\ngo 1.26.0\n");
  const saveManifest = () => write(join(baseline, "native-devkit.json"), `${JSON.stringify(manifest, null, "\t")}\n`);
  saveManifest();
  const built = join(root, "package/src/extractor/zig-out/bin");
  write(join(built, "extractor.exe"), pe(arch, 1));
  write(join(built, "headless-installer.exe"), pe(arch, 2));
  write(join(root, "package/src/core/zig-out/bin/ElectrobunCore.dll"), pe(arch, 3));
  const state = {
    archiveBytes: Buffer.from("fixture published archive"), downloads: [], commands: [],
    sourceDirty: false, extractionError: false,
  };
  const index = {
    schemaVersion: 1, product: { name: "electrobun", version: sourceVersion },
    devkit: { manifest: "native-devkit.json", schemaVersion: 1 }, abi: manifest.abi,
    platforms: { [`windows-${arch}`]: {
      target: { os: "win", arch },
      core: { url: `${releaseRoot}/electrobun-core-win-${arch}.tar.gz`, size: state.archiveBytes.length, sha256: digest(state.archiveBytes) },
    } },
  };
  const options = {
    baseVersion: sourceVersion, arch, output, root, platform: "win32", env: { SystemRoot: "C:\\Windows" },
    fetchImpl: async url => {
      state.downloads.push(url);
      if (url === `${releaseRoot}/electrobun-artifacts.json`) return new Response(JSON.stringify(index));
      assert.equal(url, index.platforms[`windows-${arch}`].core.url);
      return new Response(state.archiveBytes);
    },
    run(command, args) {
      state.commands.push({ command, args });
      if (command === "git") return args[0] === "rev-parse" ? `${"a".repeat(40)}\n` : state.sourceDirty ? " M package/src/extractor/main.zig\n" : "";
      assert.equal(command, "C:\\Windows\\System32\\tar.exe");
      assert.deepEqual([args[0], args[2], args[3]], ["-xzf", "-C", output]);
      assert.deepEqual(readFileSync(args[1]), state.archiveBytes);
      if (state.extractionError) throw new Error("fixture tar failed");
      cpSync(baseline, output, { recursive: true });
      return "";
    },
  };
  return { directory, root, baseline, built, output, manifest, saveManifest, index, state, options };
}

for (const arch of ["x64", "arm64"]) test(`creates a verified ${arch} development overlay while preserving the baseline`, async t => {
  const f = fixture(t, arch);
  f.state.sourceDirty = true;
  const originalManifest = readFileSync(join(f.baseline, "native-devkit.json"));
  const { provenance } = await prepareUpdaterLifecycleDevkit(f.options);
  assert.deepEqual(readFileSync(join(f.output, "native-devkit.json")), originalManifest);
  assert.deepEqual(readFileSync(join(f.output, "launcher.exe")), readFileSync(join(f.baseline, "launcher.exe")));
  assert.deepEqual(readFileSync(join(f.baseline, "extractor.exe")), pe(arch));
  assert.deepEqual(readFileSync(join(f.baseline, "ElectrobunCore.dll")), pe(arch));
  assert.deepEqual(provenance.replacements.map(({ path }) => path), ["extractor.exe", "headless-installer.exe", "ElectrobunCore.dll"]);
  for (const replacement of provenance.replacements) {
    const bytes = readFileSync(join(f.output, replacement.path));
    assert.deepEqual(bytes, readFileSync(join(f.root, replacement.sourcePath)));
    assert.equal(replacement.sha256, digest(bytes));
  }
  assert.equal(provenance.kind, "mixed-development-overlay");
  assert.equal(provenance.sourceCommit, "a".repeat(40));
  assert.equal(provenance.sourceDirty, true);
  assert.ok(f.state.commands.some(({ command, args }) => command === "git" &&
    args.join(" ") === "status --porcelain=v1 -- package/src/extractor package/src/core"));
  assert.equal(provenance.baseline.archiveSha256, digest(f.state.archiveBytes));
  assert.equal(provenance.baseline.manifestSha256, digest(originalManifest));
  assert.deepEqual(JSON.parse(readFileSync(join(f.output, "overlay-provenance.json"), "utf8")), provenance);
  assert.ok(!readdirSync(f.directory).some(name => name.startsWith(".updater-devkit-download-")));
});

test("derives the exact published baseline from the source version without a stale workflow pin", async t => {
  for (const sourceVersion of ["2.0.9-beta.23", "2.1.0-beta.7"]) {
    const f = fixture(t, "x64", sourceVersion);
    delete f.options.baseVersion;
    const { provenance } = await prepareUpdaterLifecycleDevkit(f.options);
    assert.equal(provenance.baseline.version, sourceVersion);
    assert.equal(f.state.downloads[0], `https://github.com/blackboardsh/electrobun/releases/download/v${sourceVersion}/electrobun-artifacts.json`);
  }
});

test("rejects a mismatching source version before downloading or creating output", async t => {
  const f = fixture(t);
  writeFileSync(join(f.root, "package/package.json"), JSON.stringify({ version: "2.0.9-beta.22" }));
  await assert.rejects(prepareUpdaterLifecycleDevkit(f.options), /Source package version must match/);
  assert.equal(f.state.downloads.length, 0);
  assert.equal(existsSync(f.output), false);
});

test("never overwrites an existing output directory", async t => {
  const f = fixture(t);
  mkdirSync(f.output);
  writeFileSync(join(f.output, "keep"), "existing user data");
  await assert.rejects(prepareUpdaterLifecycleDevkit(f.options), /output already exists/);
  assert.equal(readFileSync(join(f.output, "keep"), "utf8"), "existing user data");
  assert.equal(f.state.downloads.length, 0);
});

test("rejects untrusted baseline index identity, target, URL, and integrity fields before extraction", async t => {
  for (const mutate of [
    index => { index.schemaVersion = 2; },
    index => { index.product.version = "2.0.9-beta.20"; },
    index => { index.devkit.schemaVersion = 2; },
    index => { index.abi.core.version = 2; },
    index => { index.platforms["windows-x64"].target.arch = "arm64"; },
    index => { index.platforms["windows-x64"].core.url = "https://attacker.example/core.tar.gz"; },
    index => { index.platforms["windows-x64"].core.url = index.platforms["windows-x64"].core.url.replace("win-x64", "win-arm64"); },
    index => { index.platforms["windows-x64"].core.sha256 = "not a digest"; },
    index => { index.platforms["windows-x64"].core.size = -1; },
  ]) {
    const f = fixture(t);
    mutate(f.index);
    await assert.rejects(prepareUpdaterLifecycleDevkit(f.options));
    assert.equal(f.state.downloads.length, 1);
    assert.ok(f.state.commands.every(({ command }) => command === "git"));
    assert.equal(existsSync(f.output), false);
  }
});

test("archive byte tampering and wrong size fail before tar can execute", async t => {
  for (const mutate of [bytes => Buffer.alloc(bytes.length, 42), bytes => bytes.subarray(1), bytes => Buffer.concat([bytes, Buffer.from("extra")])]) {
    const f = fixture(t);
    f.state.archiveBytes = mutate(f.state.archiveBytes);
    await assert.rejects(prepareUpdaterLifecycleDevkit(f.options), /SHA-256 mismatch|size mismatch|exceeds expected size/);
    assert.ok(f.state.commands.every(({ command }) => command === "git"));
    assert.equal(existsSync(f.output), false);
  }
});

test("rejects wrong-architecture and malformed rebuilt binaries before downloading", async t => {
  for (const [project, name, bytes] of [
    ["extractor", "extractor.exe", pe("arm64")],
    ["extractor", "headless-installer.exe", pe("arm64")],
    ["extractor", "extractor.exe", Buffer.from("not an executable")],
    ["core", "ElectrobunCore.dll", pe("arm64")],
    ["core", "ElectrobunCore.dll", Buffer.from("not a library")],
  ]) {
    const f = fixture(t);
    writeFileSync(join(f.root, "package/src", project, "zig-out/bin", name), bytes);
    await assert.rejects(prepareUpdaterLifecycleDevkit(f.options), /Expected x64, found arm64|Invalid Windows executable/);
    assert.equal(f.state.downloads.length, 0);
    assert.equal(existsSync(f.output), false);
  }
});

test("requires the rebuilt Core library instead of silently retaining published handoff code", async t => {
  const f = fixture(t);
  rmSync(join(f.root, "package/src/core/zig-out/bin/ElectrobunCore.dll"));
  await assert.rejects(prepareUpdaterLifecycleDevkit(f.options), /ENOENT/);
  assert.equal(f.state.downloads.length, 0);
  assert.equal(existsSync(f.output), false);
});

test("invalid extracted baseline and failed extraction remove only the newly created overlay", async t => {
  for (const corrupt of [
    f => { f.manifest.product.version = "2.0.9-beta.20"; f.saveManifest(); },
    f => { writeFileSync(join(f.baseline, "launcher.exe"), pe("arm64")); },
    f => { f.state.extractionError = true; },
  ]) {
    const f = fixture(t);
    corrupt(f);
    await assert.rejects(prepareUpdaterLifecycleDevkit(f.options));
    assert.equal(existsSync(f.output), false);
    assert.ok(existsSync(f.baseline));
    assert.ok(!readdirSync(f.directory).some(name => name.startsWith(".updater-devkit-download-")));
  }
});
