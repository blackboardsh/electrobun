import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { isolatedCommands, runProjects, verifyOutputs } from "./zig-build.mjs";

const names = ["extractor", "core", "ui-core", "launcher"];
const commands = names.map(project => ({ project, cwd: join("src", project), args: ["build", "-Dcpu=baseline"] }));

test("only an explicit manual Windows choice runs the isolated build experiment", () => {
  const workflow = readFileSync(new URL("../../../../.github/workflows/performance.yml", import.meta.url), "utf8")
    .replaceAll("\r\n", "\n");
  const [header, rest] = workflow.split("\n  windows-zig:\n");
  const [job, report] = rest.split("\n  report:\n");
  assert.match(header, /windows_zig:[\s\S]*?default: 'off'/);
  assert.match(job, /^    if: github.event_name == 'workflow_dispatch' && \(inputs.windows_zig == 'arm64' \|\| inputs.windows_zig == 'x64'\)\n/);
  assert.match(report, /^    if: github.event_name != 'workflow_dispatch' \|\| \(inputs.windows_zig != 'arm64' && inputs.windows_zig != 'x64'\)\n/);
  assert.match(job, /uses: ilammy\/msvc-dev-cmd@v1\s+with:\s+arch: \$\{\{ inputs.windows_zig \}\}/);
  assert.match(job, /uses: \.\/\.github\/actions\/vendor-compiler/);
  assert.match(job, /zig_build\.py --pairs "\$env:ZIG_PAIRS" --output zig-build\.json/);
  assert.doesNotMatch(job, /cache\/save|package-release|kitchen|publish|secrets\./i);
});

test("Windows benchmark captures the four actual release builds and keeps the normal synchronous path", () => {
  const source = readFileSync(new URL("../../../build.ts", import.meta.url), "utf8");
  assert.match(source, /if \(zigSample\) \{[\s\S]+?verifyVendoredZig\(\);\s+await Promise.all\(zigProjects\(\)\)/);
  assert.match(source, /await Promise.all\(\[\.\.\.zigProjects\(\), buildMainJs\(\)\]\)/);
  assert.match(source, /return \[buildSelfExtractor\(\), buildCore\(\), buildUI\(\), buildLauncher\(\)\]/);
  assert.match(source, /zigSample.push\(\{ args, cwd \}\);\s+return;\s+\}\s+runInherited\(PATH.zig.BIN, args, cwd\)/);
});

test("serial and two-slot schedules keep the release order and never exceed the slot limit", async () => {
  for (const slots of [1, 2]) {
    let active = 0, peak = 0, ticks = 0;
    const run = async () => {
      peak = Math.max(peak, ++active);
      await Promise.resolve();
      active--;
    };
    const result = await runProjects(commands, slots, run, () => ticks++);
    assert.equal(peak, slots);
    assert.deepEqual(result.projects.map(entry => entry.project), names);
    assert.ok(result.projects.every(entry => entry.finishMs > entry.startMs && entry.finishMs < result.wallMs));
  }
  for (const slots of [0, 3, NaN]) await assert.rejects(runProjects(commands, slots, assert.fail), /slots/);
});

test("a failed project prevents new launches and drains the other worker before rejecting", async () => {
  const events = [];
  await assert.rejects(runProjects(commands, 2, async ({ project }) => {
    events.push(project);
    if (project === "extractor") throw new Error("extractor failed");
    await Promise.resolve();
    events.push("drained");
  }), /extractor failed/);
  assert.deepEqual(events, ["extractor", "core", "drained"]);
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
  const pe = Buffer.alloc(70);
  pe.writeUInt16LE(0x5a4d);
  pe.writeUInt32LE(64, 0x3c);
  pe.writeUInt32LE(0x4550, 64);
  pe.writeUInt16LE(0xaa64, 68);
  const files = [["extractor.exe", "headless-installer.exe"], ["ElectrobunCore.dll", "ElectrobunSidecars.dll"],
    ["ElectrobunUI.dll"], ["launcher.exe"]];
  for (const [index, { prefix }] of plan.entries()) {
    for (const name of files[index]) writeFileSync(join(prefix, "bin", name), pe);
  }
  const hashes = verifyOutputs(plan, "arm64");
  assert.deepEqual(Object.keys(hashes), files.flat());
  assert.match(hashes["ElectrobunUI.dll"].sha256, /^[a-f0-9]{64}$/);
  assert.throws(() => verifyOutputs(plan, "x64"), /Expected x64/);
});
