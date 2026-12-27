import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { accessSync, constants, readFileSync } from "node:fs";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const testName = "Linux CEF child removal preserves its owner and siblings";
const pass = "PASS: Linux CEF pending/ready child removal, closing parents, and OSR teardown preserve live siblings";

// Select exactly the current architecture's Bun + CEF variant. A previous
// Kitchen build for another renderer or runtime must never satisfy this check.
export function kitchenLauncher(kitchenDir, arch = process.arch) {
  const app = resolve(kitchenDir, "build/matrix/bun-cef", `dev-linux-${arch}`, "ElectrobunKitchenSink(bun-cef)-dev");
  const metadata = name => JSON.parse(readFileSync(join(app, "Resources", name), "utf8"));
  const build = metadata("build.json");
  const version = metadata("version.json");
  assert.equal(version.identifier, "sh.blackboard.electrobun-kitchen.bun-cef");
  assert.equal(version.channel, "dev");
  assert.equal(build.mainProcess, "bun");
  assert.equal(build.defaultRenderer, "cef");
  assert.ok(build.availableRenderers?.includes("cef"), "Kitchen must bundle CEF");
  const bin = join(app, "bin");
  accessSync(join(bin, "libcef.so"), constants.R_OK);
  for (const file of ["launcher", "bun"]) accessSync(join(bin, file), constants.X_OK);
  return join(bin, "launcher");
}

export function lifecycleEnvironment(parent) {
  const env = { ...parent };
  for (const key of ["AUTO_RUN", "AUTO_RUN_CATEGORY", "AUTO_RUN_WGPU"]) delete env[key];
  return { ...env, AUTO_RUN_TEST_NAME: testName, ELECTROBUN_KITCHEN_COVERAGE: "full",
    ELECTROBUN_TRACE_CEF_NAVIGATION: "1" };
}

// Kitchen observes the HTTP request before the final sibling load necessarily
// commits. Require that navigation and the server-backed Kitchen assertion.
// Only the launcher can prove that all browsers closed after the test returned.
export function verifyLifecycle(output) {
  // A zygote child can abort even when both the launcher and Kitchen succeed.
  assert.doesNotMatch(output, /stack smashing detected/, "CEF helper aborted during shutdown");
  const live = new Set();
  const created = new Set();
  let sibling, resumed, liveOSR, pendingOSR;
  for (const [, id, event, detail] of output.matchAll(
    /\[CEF navigation\] time=\d+ms view=(\d+) event=([\w-]+) code=-?\d+ detail=([^\r\n]*)/g,
  )) {
    if (event === "browser-created") {
      assert.ok(!created.has(id), `Duplicate CEF creation for view ${id}`);
      created.add(id);
      live.add(id);
      if (liveOSR) pendingOSR = id;
    } else if (event === "browser-close") {
      assert.ok(live.delete(id), `Unmatched CEF close for view ${id}`);
    } else if (event === "execute-url") {
      assert.ok(live.has(id), `Navigation outside the lifetime of CEF view ${id}`);
      if (detail.endsWith("/sibling")) sibling = id;
      if (detail.endsWith("/osr-live")) liveOSR = id;
      if (detail.endsWith("/after-osr-parent-close")) resumed = id;
    }
  }
  assert.ok(created.size, "No CEF lifecycle trace");
  assert.ok(!live.size, `Unclosed CEF views: ${[...live].join(", ")}`);
  assert.ok(liveOSR && pendingOSR, "Missing live or pending OSR browser");
  assert.ok(sibling && sibling !== liveOSR && sibling === resumed, "Sibling did not navigate after OSR parent close");
  assert.ok(output.includes(pass), "Missing Linux CEF sibling assertion");
  assert.ok(output.includes("Auto-run test complete. Exiting with code 0"), "Kitchen single test did not pass");
  assert.ok(output.includes("[stopEventLoop] All CEF browsers closed"), "Missing CEF shutdown barrier");
  return created.size;
}

// The launcher starts Bun and CEF helpers. Bound the entire process group,
// including descendants that might keep stdout open after their parent exits.
export async function runLifecycle(launcher, timeoutMs = 120_000) {
  // The wrapper uses HOME/.cache. A warm profile can skip the child processes
  // that exercise the zygote exit path. Leave the caller's profile untouched.
  const home = await mkdtemp(join(tmpdir(), "electrobun-cold-cef-"));
  try {
    const env = lifecycleEnvironment(process.env);
    if (env.HOME && env.DISPLAY) env.XAUTHORITY ??= join(env.HOME, ".Xauthority");
    Object.assign(env, { HOME: home, XDG_CACHE_HOME: join(home, ".cache"), XDG_CONFIG_HOME: join(home, ".config") });
    return await launchKitchen(launcher, timeoutMs, env);
  } finally {
    await rm(home, { recursive: true, force: true, maxRetries: 4 });
  }
}

async function launchKitchen(launcher, timeoutMs, env) {
  const child = spawn(launcher, [], { cwd: dirname(launcher), env,
    detached: true, stdio: ["ignore", "pipe", "pipe"] });
  const output = { stdout: "", stderr: "" };
  let closed = false;
  const stop = () => {
    if (!child.pid || closed) return;
    try { process.kill(-child.pid, "SIGKILL"); }
    catch (error) { if (error.code !== "ESRCH") throw error; }
  };
  process.once("SIGINT", stop);
  process.once("SIGTERM", stop);
  let timer;
  try {
    await new Promise((resolveRun, reject) => {
      timer = setTimeout(() => reject(new Error(`CEF lifecycle timed out after ${timeoutMs}ms`)), timeoutMs);
      for (const stream of ["stdout", "stderr"]) {
        child[stream].setEncoding("utf8").on("data", chunk => {
          output[stream] += chunk;
          if (output[stream].length > 2 * 1024 * 1024) reject(new Error(`Excessive CEF ${stream}`));
        });
      }
      child.once("error", reject);
      child.once("close", (code, signal) => {
        closed = true;
        if (code === 0) resolveRun();
        else reject(new Error(`Kitchen launcher failed (${signal ?? code})`));
      });
    });
    return verifyLifecycle(output.stderr + "\n" + output.stdout);
  } catch (error) {
    stop();
    throw new Error(`${error.message}\n${output.stderr}\n${output.stdout}`, { cause: error });
  } finally {
    clearTimeout(timer);
    child.stdout.destroy();
    child.stderr.destroy();
    process.off("SIGINT", stop);
    process.off("SIGTERM", stop);
  }
}

if (import.meta.main ?? (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url))) {
  assert.equal(process.platform, "linux", "Run this Kitchen fixture on Linux");
  const launcher = kitchenLauncher(process.argv[2] ?? resolve(import.meta.dirname, "../../kitchen"));
  const count = await runLifecycle(launcher);
  console.log(`PASS Linux CEF sibling navigation and clean shutdown (${count}/${count} browsers closed)`);
}
