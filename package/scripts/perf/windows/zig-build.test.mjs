import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { runInNewContext } from "node:vm";
import { isolatedCommands, verifyOutputs } from "./zig-build.mjs";

const names = ["extractor", "core", "ui-core", "launcher"];
const commands = names.map(project => ({ project, cwd: join("src", project), args: ["build", "-Dcpu=baseline"] }));

test("only an explicit manual Windows choice runs the isolated build experiment", () => {
  const workflow = readFileSync(new URL("../../../../.github/workflows/performance.yml", import.meta.url), "utf8")
    .replaceAll("\r\n", "\n");
  const [header, rest] = workflow.split("\n  windows-zig:\n");
  const job = rest.split(/^  [\w-]+:$/m)[0];
  const report = workflow.split("\n  report:\n")[1];
  assert.match(header, /windows_zig:[\s\S]*?default: 'off'/);
  assert.match(job, /^    if: github.event_name == 'workflow_dispatch' && \(inputs.windows_zig == 'arm64' \|\| inputs.windows_zig == 'x64'\)\n/);
  const condition = report.match(/^    if: (.+)$/m)[1];
  for (const event_name of ["workflow_dispatch", "schedule", "push"]) {
    for (const windows_zig of ["x64", "arm64", "off"]) {
      const inputs = {windows_zig, studio_baseline: "", studio_version: "", native_rpc: false};
      assert.equal(runInNewContext(condition, {github: {event_name}, inputs}),
        event_name !== "workflow_dispatch" || windows_zig === "off");
    }
  }
  assert.match(job, /uses: ilammy\/msvc-dev-cmd@v1\s+with:\s+arch: \$\{\{ inputs.windows_zig \}\}/);
  assert.match(job, /uses: \.\/\.github\/actions\/vendor-compiler/);
  assert.match(job, /zig_build\.py --pairs "\$env:ZIG_PAIRS" --output zig-build\.json/);
  assert.doesNotMatch(job, /cache\/save|package-release|kitchen|publish|secrets\./i);
});

test("the diagnostic and production paths capture the same release commands before JS bundling", () => {
  const source = readFileSync(new URL("../../../build.ts", import.meta.url), "utf8");
  assert.match(source, /if \(args\["windows-zig-sample"\]\) \{[\s\S]+?verifyVendoredZig\(\);\s+const commands = releaseProjects\(await Promise\.all\(zigProjects\(\)\)/);
  assert.match(source, /await measureZigSample\(commands, PATH.zig.BIN, runInherited, ARCH, ZIG_VERSION\)/);
  assert.match(source, /await buildWindowsProjects\(await Promise\.all\(zigProjects\(\)\), \{[^}]+runSync: runInherited,[^}]+\}\);\s+await buildMainJs\(\)/);
  assert.match(source, /return \[buildSelfExtractor\(\), buildCore\(\), buildUI\(\), buildLauncher\(\)\]/);
});

test("only the isolated global cache is shared and every installed PE must match the target", t => {
  const root = mkdtempSync(join(tmpdir(), "zig sample "));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  assert.throws(() => isolatedCommands(commands, "."), /driver/);
  assert.throws(() => isolatedCommands(commands.slice(0, 3), root), /dependencies/);
  const plan = isolatedCommands(commands, root);
  for (const { project, args, prefix } of plan) {
    assert.deepEqual(args, ["build", "-Dcpu=baseline", "--prefix", join(root, "out", project),
      "--cache-dir", join(root, "local", project)]);
    mkdirSync(join(prefix, "bin"), { recursive: true });
  }
  assert.throws(() => isolatedCommands(commands, root), /empty install/);
  assert.throws(() => verifyOutputs(plan, "arm64"), /ENOENT/);
  const pe = Buffer.alloc(1024);
  pe.writeUInt16LE(0x5a4d);
  pe.writeUInt32LE(64, 0x3c);
  pe.writeUInt32LE(0x4550, 64);
  pe.writeUInt16LE(0xaa64, 68);
  pe.writeUInt16LE(1, 70);
  pe.writeUInt16LE(240, 84);
  pe.writeUInt16LE(0x20b, 88);
  pe.writeUInt32LE(512, 88 + 60);
  pe.write(".text", 328);
  pe.writeUInt32LE(512, 328 + 16);
  pe.writeUInt32LE(512, 328 + 20);
  const files = [["extractor.exe", "headless-installer.exe"], ["ElectrobunCore.dll", "ElectrobunSidecars.dll"],
    ["ElectrobunUI.dll"], ["launcher.exe"]];
  for (const [index, { prefix }] of plan.entries()) {
    for (const name of files[index]) writeFileSync(join(prefix, "bin", name), pe);
  }
  const hashes = verifyOutputs(plan, "arm64");
  assert.deepEqual(Object.keys(hashes), files.flat());
  assert.match(hashes["ElectrobunUI.dll"].sha256, /^[a-f0-9]{64}$/);
  assert.throws(() => verifyOutputs(plan, "x64"), /Expected x64/);
  const file = join(plan[0].prefix, "bin", "extractor.exe");
  const before = hashes["extractor.exe"];
  assert.equal(before.sections[0].name, ".text");
  pe.writeUInt32LE(777, 72);
  writeFileSync(file, pe);
  const stamp = verifyOutputs(plan, "arm64")["extractor.exe"];
  assert.equal(stamp.coffTimeDateStamp, 777);
  assert.notEqual(stamp.sha256, before.sha256);
  assert.notEqual(stamp.headersSha256, before.headersSha256);
  assert.deepEqual(stamp.sections, before.sections);
  pe[600] = 1;
  writeFileSync(file, pe);
  const code = verifyOutputs(plan, "arm64")["extractor.exe"];
  assert.notEqual(code.sha256, stamp.sha256);
  assert.equal(code.headersSha256, stamp.headersSha256);
  assert.notEqual(code.sections[0].sha256, stamp.sections[0].sha256);
  pe.writeUInt32LE(4096, 328 + 20);
  writeFileSync(file, pe);
  assert.throws(() => verifyOutputs(plan, "arm64"), /section extent/);
});
