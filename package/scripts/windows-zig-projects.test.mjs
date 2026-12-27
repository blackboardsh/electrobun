import assert from "node:assert/strict";
import { join } from "node:path";
import test from "node:test";
import { buildWindowsProjects, releaseProjects, runProjects, spawnProject } from "./windows-zig-projects.mjs";

const names = ["extractor", "core", "ui-core", "launcher"];
const root = join(process.cwd(), "Project 雪");
const zig = join(root, "vendors", "zig", "zig.exe");
const target = "x86_64-windows-gnu";
const release = {root, zig, target, release: true, actions: "true", native: true, runSync: assert.fail};
function plan(target) {
  return names.map(project => ({
    cwd: join(root, "src", project),
    args: ["build", project === "extractor" ? "-Doptimize=ReleaseFast" : "-Doptimize=ReleaseSmall",
      "-Dtarget=" + target, "-Dcpu=baseline", ...(project === "ui-core" ? ["-Dtools=false"] : [])],
  }));
}
const commands = releaseProjects(plan(target), root, target);

test("local, cross-target and custom-cache builds retain the synchronous Windows invocation", async () => {
  for (const overrides of [{actions: undefined}, {actions: "false"}, {release: false}, {native: false},
    {localCache: "D:\\shared"}, {localCache: "../cache"}, {localCache: ".zig-cache/../../shared"},
    {localCache: "\\\\server\\shared"}, {localCache: "D:shared"}]) {
    const commands = plan(target);
    if (overrides.release === false) commands[0].args.splice(1, 1);
    const called = [];
    await buildWindowsProjects(commands, {...release, ...overrides, runSync: (...args) => called.push(args)}, assert.fail);
    assert.deepEqual(called, commands.map(({args, cwd}) => [zig, args, cwd]));
  }
});

test("both native release targets reuse freed slots without waiting for the slow extractor", async () => {
  for (const target of ["x86_64-windows-gnu", "aarch64-windows-gnu"]) {
    const commands = plan(target);
    const called = [];
    const pending = commands.map(() => Promise.withResolvers());
    const localCache = target === "x86_64-windows-gnu" ? ".zig-cache/compiler" : undefined;
    const result = buildWindowsProjects(commands, {...release, target, localCache}, (...args) => {
      called.push(args);
      return pending[called.length - 1].promise;
    });
    assert.equal(called.length, 2);
    pending[1].resolve();
    await Promise.resolve();
    assert.equal(called.length, 3);
    pending[2].resolve();
    await Promise.resolve();
    assert.deepEqual(called, commands.map(({args, cwd}) => [zig, args, cwd]));
    pending[3].resolve();
    pending[0].resolve();
    await result;
  }
});

test("changed release command sets fail before either compiler starts", async () => {
  for (const mutate of [
    list => list.pop(), list => list.push(list[1]), list => list.reverse(), list => list[1] = list[0],
    list => list[1].cwd = join(root, "other", "core"),
    list => list[2].args.pop(), list => list[3].args[2] = "-Dtarget=aarch64-windows-gnu",
    list => list[0].args.push("--prefix", root), list => list[1].args.push("--cache-dir", root),
    list => list[0].args[0] = "test", list => list[2].args[1] = "-Doptimize=ReleaseFast",
  ]) {
    const list = plan(target);
    mutate(list);
    const calls = [];
    await assert.rejects(buildWindowsProjects(list, release, (...args) => calls.push(args)), /Review Windows Zig/);
    assert.equal(calls.length, 0);
  }
});

test("an interrupted compiler preserves its cancellation and drains the other slot despite a second failure", async () => {
  const cancelled = Object.assign(new Error("compiler cancelled"), {signal: "SIGTERM"});
  const slots = [Promise.withResolvers(), Promise.withResolvers()];
  let next = 0, settled = false;
  const result = buildWindowsProjects(commands, release, () => slots[next++].promise);
  const check = assert.rejects(result, err => err === cancelled).finally(() => { settled = true; });
  slots[1].reject(cancelled);
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(settled, false);
  slots[0].reject(new Error("second failure"));
  await check;
  assert.equal(next, 2);
});

test("the compiler process inherits its environment, working directory, exact argv and full exit status", async () => {
  // Exercise the same asynchronous child API without requiring Zig.
  const cwd = process.cwd();
  const marker = "ELECTROBUN_TEST_ZIG_SPAWN_" + process.pid;
  process.env[marker] = "inherited";
  try {
    await spawnProject(process.execPath, ["-e", `
      if (process.cwd() !== ${JSON.stringify(cwd)} || process.env.${marker} !== "inherited"
          || process.argv[1] !== "argument & 雪") process.exit(31);
    `, "argument & 雪"], cwd);
  } finally {
    delete process.env[marker];
  }
  await assert.rejects(spawnProject(process.execPath, ["-e", "process.exit(23)"], cwd),
    err => err.code === 23 && err.signal === null && err.message.includes("0x00000017") && err.message.includes(cwd));
  await assert.rejects(spawnProject(join(cwd, "absent-compiler"), [], cwd), {code: "ENOENT"});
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
