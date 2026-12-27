// Invoked by build.ts only under the Windows benchmark driver. Production
// builds never import this file or redirect their installs and caches.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { basename, isAbsolute, join } from "node:path";
import { assertWindowsBinaryArchitecture } from "../../windows-binary-architecture.mjs";
import { runProjects, spawnProject } from "../../windows-zig-projects.mjs";

const outputs = {
  extractor: ["extractor.exe", "headless-installer.exe"],
  core: ["ElectrobunCore.dll", "ElectrobunSidecars.dll"],
  "ui-core": ["ElectrobunUI.dll"],
  launcher: ["launcher.exe"],
};

export function isolatedCommands(commands, root) {
  assert.ok(root && isAbsolute(root), "Run the Windows Zig benchmark driver");
  assert.deepEqual(commands.map(({ cwd }) => basename(cwd)), Object.keys(outputs),
    "Review new release build dependencies before adding them to the experiment");
  assert.ok(!existsSync(join(root, "out")), "Each phase requires an empty install prefix");
  return commands.map(({ args, cwd }) => {
    assert.equal(args[0], "build");
    const project = basename(cwd);
    // Local caches and installs are always project-specific.
    const prefix = join(root, "out", project);
    return { project, cwd, prefix, args: [...args, "--prefix", prefix,
      "--cache-dir", join(root, "local", project)] };
  });
}

const hash = bytes => createHash("sha256").update(bytes).digest("hex");

// Only after the existing architecture check. When cold builds differ, keep
// enough evidence to distinguish header churn from changed executable code.
// The whole-file digest always covers the original bytes.
function peSections(bytes) {
  const pe = bytes.readUInt32LE(0x3c);
  const count = bytes.readUInt16LE(pe + 6);
  const optionalSize = bytes.readUInt16LE(pe + 20);
  const optional = pe + 24;
  const table = optional + optionalSize;
  assert.ok(count && count <= 96 && optionalSize >= 68 && table + 40 * count <= bytes.length,
    "Invalid Windows section table");
  assert.equal(bytes.readUInt16LE(optional), 0x20b, "Expected a PE32+ release");
  const end = bytes.readUInt32LE(optional + 60);
  assert.ok(end >= table + 40 * count && end <= bytes.length, "Invalid PE header size");
  const sections = [];
  for (let i = 0; i < count; ++i) {
    const row = table + 40 * i;
    const name = bytes.toString("ascii", row, row + 8).split("\0", 1)[0];
    const size = bytes.readUInt32LE(row + 16);
    const offset = bytes.readUInt32LE(row + 20);
    if (!size) continue; // Uninitialized memory has no file bytes.
    assert.ok(offset >= end && offset + size <= bytes.length, "Invalid PE section extent");
    sections.push({ name, offset, bytes: size, sha256: hash(bytes.subarray(offset, offset + size)) });
  }
  return { coffTimeDateStamp: bytes.readUInt32LE(pe + 8), checksum: bytes.readUInt32LE(optional + 64),
    headersSha256: hash(bytes.subarray(0, end)), sections };
}

export function verifyOutputs(commands, arch) {
  const files = {};
  for (const { project, prefix } of commands) {
    for (const name of outputs[project]) {
      const path = join(prefix, "bin", name);
      assertWindowsBinaryArchitecture(path, arch);
      const bytes = readFileSync(path);
      files[name] = { bytes: bytes.length, sha256: hash(bytes), ...peSections(bytes) };
    }
  }
  return files;
}

export async function measureZigSample(releaseCommands, zig, runInherited, arch, zigVersion) {
  const root = process.env.ELECTROBUN_ZIG_SAMPLE_ROOT;
  const slots = Number(process.env.ELECTROBUN_ZIG_SAMPLE_SLOTS);
  const commands = isolatedCommands(releaseCommands, root);
  assert.equal(process.env.ZIG_GLOBAL_CACHE_DIR, join(root, "global"), "Expected the isolated global Zig cache");
  const execute = slots === 1 ? runInherited : spawnProject;
  const timing = await runProjects(commands, slots, ({ args, cwd }) => execute(zig, args, cwd));
  const files = verifyOutputs(commands, arch);
  const receipt = { arch, zigVersion, runtime: process.versions.bun, slots, ...timing, files,
    releaseArgs: releaseCommands.map(({ args }) => args) };
  writeFileSync(join(root, "sample.json"), JSON.stringify(receipt), { flag: "wx" });
}
