// Invoked by build.ts only under the Windows benchmark driver. Production
// builds never import this file or redirect their installs and caches.
import assert from "node:assert/strict";
import { runProjects, spawnProject } from "../../windows-zig-projects.mjs";
import { createHash } from "node:crypto";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { basename, isAbsolute, join } from "node:path";
import { assertWindowsBinaryArchitecture } from "../../windows-binary-architecture.mjs";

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

export function verifyOutputs(commands, arch) {
  const files = {};
  for (const { project, prefix } of commands) {
    for (const name of outputs[project]) {
      const path = join(prefix, "bin", name);
      assertWindowsBinaryArchitecture(path, arch);
      const bytes = readFileSync(path);
      files[name] = { bytes: bytes.length, sha256: createHash("sha256").update(bytes).digest("hex") };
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
