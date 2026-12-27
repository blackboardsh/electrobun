import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { systemTarBinary } from "../../windows-tar.mjs";
import { measure, plan, stage } from "./published.mjs";

const version = "2.0.9-beta.55";
const env = {STUDIO_VERSION: version, STUDIO_TARGET: "linux-x64", STUDIO_CPU: "true", STUDIO_SAMPLES: "4", STUDIO_WORKLOAD: "all"};
const linux = patch => plan({...env, ...patch}, "linux", "x64");
const digest = bytes => createHash("sha256").update(bytes).digest("hex");

function scratch(t) {
  const dir = mkdtempSync(join(tmpdir(), "studio-test-"));
  t.after(() => rmSync(dir, {recursive: true, force: true}));
  return dir;
}

test("only native desktop targets, exact published betas and balanced round counts", () => {
  for (const [platform, host] of [["darwin", "macos"], ["linux", "linux"], ["win32", "windows"]]) {
    for (const arch of ["arm64", "x64"]) {
      const target = host + "-" + arch;
      assert.equal(plan({...env, STUDIO_TARGET: target}, platform, arch).target, target);
    }
  }
  for (const input of ["latest", "v" + version, version + "\n", version + "/../", "2.0.9", "2.0.9-beta.5+extra"]) {
    assert.throws(() => linux({STUDIO_VERSION: input}), /beta/);
    assert.throws(() => linux({STUDIO_BASELINE: input}), /beta/);
  }
  assert.throws(() => linux({STUDIO_TARGET: "linux-arm64"}), /native/);
  assert.throws(() => linux({STUDIO_SAMPLES: "3"}), /settings/);
  assert.throws(() => linux({STUDIO_WORKLOAD: "constructor"}), /workload/);
  assert.throws(() => linux({STUDIO_WORKLOAD: "metal-editor", STUDIO_CPU: "false"}), /Metal/);
  const metal = plan({...env, STUDIO_TARGET: "macos-arm64", STUDIO_CPU: "false", STUDIO_WORKLOAD: "metal-editor"}, "darwin", "arm64");
  assert.deepEqual(metal.jobs[0].args.slice(-2), ["--editor", "--metal-timing"]);
});

test("single, same-kit and two-kit runs preserve both modes and archive each workload separately", async t => {
  for (const baseline of ["", version, "2.0.9-beta.54"]) {
    const config = linux({STUDIO_BASELINE: baseline});
    const root = scratch(t), results = join(root, "reports"), summary = join(root, "summary.md");
    const prepared = [], launches = [];
    await measure(config, results, {
      summary,
      prepare(work, version) {
        prepared.push(version);
        return {kit: join(work, version), receipt: {version}};
      },
      run(node, args) {
        launches.push(args);
        assert.equal(node, process.execPath);
        assert.deepEqual(args.slice(1, 10), ["--suite", "app", "--samples", "4", "--mode", "both", "--order", "abba", "--cpu"]);
        assert.ok(args[args.indexOf("--devkit") + 1].endsWith(version));
        if (baseline) assert.ok(args[args.indexOf("--baseline-devkit") + 1].endsWith(baseline));
        else assert.ok(!args.includes("--baseline-devkit"));
        return JSON.stringify({devkitVersion: version, metrics: {mount_ms: 4}, ...(baseline && {
          baseline: {devkitVersion: baseline},
          balancedDeltas: {mount_ms: {blocks: 2, median: -1, mad: 0.3}, metal_gpu_p50_ms: {blocks: 0}},
        })});
      },
    });
    assert.deepEqual(prepared, baseline && baseline !== version ? [version, baseline] : [version]);
    assert.deepEqual(launches.map(args => args[10]), ["--idle-seconds", "--input", "--editor"]);
    const report = readFileSync(summary, "utf8");
    assert.ok(report.includes(baseline ? "| mount_ms | 4 | -1 | 0.3 | 2 |" : "| mount_ms | 4 | — | — | — |"));
    if (baseline) assert.ok(report.includes("| metal_gpu_p50_ms | — | — | — | 0 |"));
    for (const name of ["releases", "startup", "input", "editor"]) assert.ok(existsSync(join(results, name + ".json")));
  }
});

function source(t) {
  const root = scratch(t);
  const manifest = JSON.parse(readFileSync(new URL("../../fixtures/native-devkit.macos-arm64.json", import.meta.url)));
  manifest.product.version = version;
  manifest.target = {os: "linux", arch: "x64"};
  function write(path, bytes) {
    mkdirSync(dirname(join(root, path)), {recursive: true});
    writeFileSync(join(root, path), bytes);
  }
  // Minimal ELF headers allow the normal devkit verifier to run without native compilation.
  const elf = Buffer.alloc(64);
  elf.writeUInt32BE(0x7f454c46);
  elf.set([2, 1, 1], 4);
  elf.writeUInt16LE(2, 16);
  elf.writeUInt16LE(62, 18);
  elf.writeUInt32LE(1, 20);
  elf.writeUInt16LE(64, 52);
  for (const file of Object.values(manifest.layout.runtime).flat()) write(file, elf);
  const sdk = manifest.layout.sdks;
  for (const dir of [sdk.javascript.preload, sdk.odin.collection]) mkdirSync(join(root, dir), {recursive: true});
  for (const path of [sdk.javascript.main, sdk.javascript.browser, sdk.javascript.config,
    ...Object.values(sdk.javascript.exports), sdk.zig.entrypoint, sdk.rust.manifest, sdk.odin.entrypoint,
    sdk.go.root + "/electrobun.go", sdk.rust.root + "/electrobun.rs"]) write(path, "// fixture");
  write(sdk.go.manifest, "module electrobun\n\ngo 1.26.0\n");
  write("native-devkit.json", JSON.stringify(manifest));
  return {manifest, archive: execFileSync(systemTarBinary(), ["-czf", "-", "-C", root, "."])};
}

test("verify URL, target, size and digest before extracting, then verify native binaries", async t => {
  const {manifest, archive} = source(t);
  const base = "https://github.com/blackboardsh/electrobun/releases/download/v" + version;
  const core = {url: base + "/electrobun-core-linux-x64.tar.gz", size: archive.length, sha256: digest(archive)};
  const entry = {core, target: manifest.target};
  const index = {schemaVersion: 1, product: manifest.product, abi: manifest.abi,
    devkit: {manifest: "native-devkit.json", schemaVersion: 1}, platforms: {"linux-x64": entry}};
  for (const [patch, error] of [
    [{target: {os: "linux", arch: "arm64"}}, /target/],
    [{core: {...core, url: "https://elsewhere.invalid/kit"}}, /URL/],
    [{core: {...core, size: archive.length + 1}}, /size mismatch/],
    [{core: {...core, sha256: "0".repeat(64)}}, /SHA-256 mismatch/],
    [{}, null],
  ]) {
    const work = scratch(t);
    const promise = stage(work, version, linux(), (url, path) => {
      if (url === base + "/electrobun-artifacts.json") {
        writeFileSync(path, JSON.stringify({...index, platforms: {"linux-x64": {...entry, ...patch}}}));
      } else {
        assert.equal(url, core.url);
        writeFileSync(path, archive);
      }
    });
    if (error) {
      await assert.rejects(promise, error);
      assert.ok(!existsSync(join(work, version, "kit")));
    } else {
      const {receipt, kit} = await promise;
      assert.equal(receipt.sha256, core.sha256);
      assert.ok(existsSync(join(kit, "native-devkit.json")));
    }
  }
});
