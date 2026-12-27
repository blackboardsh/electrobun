import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { isAbsolute, join } from "node:path";

// Only the measured release projects can overlap. Each installs to its own
// zig-out and has its own local cache. Never silently schedule a new project,
// custom install path or extra stage alongside one of these builds.
const projects = ["extractor", "core", "ui-core", "launcher"];
export function releaseProjects(commands, root, target) {
  assert.ok(isAbsolute(root), "Expected the absolute package path");
  assert.ok(["aarch64-windows-gnu", "x86_64-windows-gnu"].includes(target), "Expected a Windows target");
  assert.equal(commands.length, projects.length, "Review Windows Zig project dependencies");
  return commands.map(({ cwd, args }, index) => {
    const project = projects[index];
    assert.equal(cwd, join(root, "src", project), "Review Windows Zig project dependencies");
    const optimize = project === "extractor" ? "ReleaseFast" : "ReleaseSmall";
    assert.deepEqual(args, ["build", "-Doptimize=" + optimize, "-Dtarget=" + target, "-Dcpu=baseline",
      ...(project === "ui-core" ? ["-Dtools=false"] : [])], "Review Windows Zig release options for " + project);
    return {project, cwd, args};
  });
}

export function spawnProject(command, args, cwd) {
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, { cwd, stdio: "inherit" });
    child.once("error", reject);
    child.once("close", (code, signal) => {
      if (code === 0 && !signal) return resolve();
      const status = signal ? "signal " + signal : "exit status 0x" + ((code ?? 1) >>> 0).toString(16).padStart(8, "0").toUpperCase();
      reject(Object.assign(new Error(`${[command, ...args].map(value => JSON.stringify(value)).join(" ")} failed with ${status}\ncwd: ${cwd}`),
        {code, signal}));
    });
  });
}

// Keep Zig's internal scheduling. Stop assigning pending work on the first
// error (including a cancelled compiler) and join every child already running.
export async function runProjects(commands, slots, run, now = () => performance.now()) {
  assert.ok(slots === 1 || slots === 2, "Expected one or two Zig build slots");
  const start = now();
  const projects = [];
  let next = 0;
  let failure;
  async function worker() {
    while (!failure && next < commands.length) {
      const command = commands[next++];
      const timing = { project: command.project, startMs: now() - start };
      projects.push(timing);
      try {
        await run(command);
        timing.finishMs = now() - start;
      } catch (error) {
        failure ??= error || new Error("Zig build failed");
      }
    }
  }
  await Promise.all(Array.from({ length: slots }, worker));
  if (failure) throw failure;
  return { wallMs: now() - start, projects };
}

export async function buildWindowsProjects(commands, { root, target, native, release, actions, localCache, zig, runSync }, runAsync = spawnProject) {
  // Only the default and the release runner's project-relative directory
  // are known to be isolated. A custom local cache can cross project roots.
  const isolated = localCache === undefined || localCache === ".zig-cache/compiler";
  if (!release || !native || actions !== "true" || !isolated) {
    for (const { cwd, args } of commands) runSync(zig, args, cwd);
    return;
  }
  const plan = releaseProjects(commands, root, target);
  const timing = await runProjects(plan, 2, ({ args, cwd }) => runAsync(zig, args, cwd));
  console.log("Windows Zig builds (two slots)", JSON.stringify(timing));
}
