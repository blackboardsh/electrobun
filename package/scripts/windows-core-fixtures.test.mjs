import assert from "node:assert/strict";
import { appendFile, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { CORE_ARCHITECTURE_TESTS } from "./core-architecture-coverage.mjs";
import { synchronizationBuildArgs, synchronizationTargets } from "./core-synchronization-stress.mjs";
import { sealWindowsFixtures, stagedWindowsPackage, stageWindowsFixtures, synchronizationFixtures, windowsTargets } from "./windows-core-fixtures.mjs";

const origin = { run: "445", commit: "5".repeat(40) };
const fixtures = synchronizationFixtures(windowsTargets);
test("legacy builds compile locally and partially configured downloads fail closed", () => {
  const directory = tmpdir(), digest = "d".repeat(64);
  const path = {ELECTROBUN_WINDOWS_CORE_FIXTURES: directory};
  const hash = {ELECTROBUN_WINDOWS_CORE_FIXTURES_SHA256: digest};
  assert.equal(stagedWindowsPackage({}), null);
  assert.equal(stagedWindowsPackage({ELECTROBUN_WINDOWS_CORE_FIXTURES: "", ELECTROBUN_WINDOWS_CORE_FIXTURES_SHA256: ""}), null);
  assert.throws(() => stagedWindowsPackage(path), /manifest digest/);
  assert.throws(() => stagedWindowsPackage(hash), /download path/);
  assert.throws(() => stagedWindowsPackage({...hash, ELECTROBUN_WINDOWS_CORE_FIXTURES: "fixtures"}), /download path/);
  assert.deepEqual(stagedWindowsPackage({...path, ...hash}), {directory, digest});
});
function pe(arch) {
  const bytes = Buffer.alloc(96);
  bytes.write("MZ");
  bytes.writeUInt32LE(64, 0x3c);
  bytes.write("PE", 64);
  bytes.writeUInt16LE(arch === "arm64" ? 0xaa64 : 0x8664, 68);
  return bytes;
}

async function prepare(t) {
  const parent = await mkdtemp(join(tmpdir(), "eb-stage-test-"));
  t.after(() => rm(parent, { recursive: true, force: true }));
  const directory = join(parent, "build");
  await mkdir(directory);
  for (const { name, arch } of fixtures) await writeFile(join(directory, name), pe(arch));
  const digest = await sealWindowsFixtures(directory, origin);
  const stage = async (expected = origin, hash = digest) => {
    const destination = await mkdtemp(join(parent, "run-"));
    await stageWindowsFixtures(directory, expected, hash, destination);
    return destination;
  };
  return { directory, stage };
}

test("the producer and native ARM runner use the complete target, mode and fixture matrix", () => {
  const consumer = synchronizationTargets({ platform: "win32", processArch: "arm64",
    machine: "arm64", env: {}, queryWindowsArchitecture: () => "arm64" });
  assert.deepEqual(synchronizationFixtures(consumer), fixtures);
  assert.equal(new Set(fixtures.map(item => item.name)).size, 8);
  const filters = CORE_ARCHITECTURE_TESTS.flatMap(test => ["--test-filter", test]);
  for (const target of ["aarch64-windows-gnu", "x86_64-windows-gnu"]) {
    for (const optimize of ["ReleaseFast", "ReleaseSmall"]) {
      for (const fixture of ["adapter", "core"]) {
        const item = fixtures.find(x => x.target === target && x.optimize === optimize && x.fixture === fixture);
        assert.equal(item.name, `core-sync-${target}-${optimize}-${fixture}.exe`);
        const args = synchronizationBuildArgs(item, "tmp", item.name, filters);
        assert.equal(args[args.indexOf("-target") + 1], target);
        assert.ok(args.includes("-O" + optimize));
        if (fixture === "core") assert.deepEqual(args.slice(-filters.length), filters);
        else assert.ok(!args.includes("--test-filter"));
      }
    }
  }
  const native = [{ target: "native", arch: "arm64" }];
  assert.equal(synchronizationFixtures(native).length, 4);
  const negative = synchronizationFixtures(native, true);
  assert.deepEqual(negative.map(x => x.name), ["core-sync-native-ReleaseFast-adapter", "core-sync-native-ReleaseSmall-adapter"]);
});

test("staging retains only the eight exact binaries and binds them to this checkout and run", async t => {
  const { stage } = await prepare(t);
  const directory = await stage();
  for (const { name, arch } of fixtures) assert.deepEqual(await readFile(join(directory, name)), pe(arch));
  await assert.rejects(stage({ ...origin, run: "100" }), /do not match/);
  await assert.rejects(stage({ ...origin, commit: "0".repeat(40) }), /do not match/);
  await assert.rejects(stage(origin, "0".repeat(64)), /manifest digest/);
  await assert.rejects(stage(origin, ""), /manifest digest/);
});

test("corrupt, missing, extra and mislabeled binaries fail before execution", async t => {
  const { directory, stage } = await prepare(t);
  const extra = join(directory, "other.dll");
  await writeFile(extra, "extra");
  await assert.rejects(stage(), /complete Windows Core/);
  await rm(extra);
  const path = join(directory, fixtures[0].name);
  await appendFile(path, "trailing bytes");
  await assert.rejects(stage(), /do not match/);
  await writeFile(path, pe("x64"));
  await assert.rejects(stage(), /Expected arm64/);
  await rm(path);
  await assert.rejects(stage(), /complete Windows Core/);
});
