import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync, readFileSync, readdirSync, realpathSync } from "node:fs";
import { rm } from "node:fs/promises";
import { createServer } from "node:net";
import { homedir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";

// A single Kitchen run proves sharing, isolation and view recreation. This
// runner requires a separate, successfully exited seed process before checking
// the same profiles in a fresh app process. It never treats an empty profile as
// a successful restart check.
if (process.platform !== "darwin") {
  console.log("macOS CEF restart persistence test skipped on this platform.");
} else {
  let appArgument = process.argv[2] || process.env.ELECTROBUN_KITCHEN_APP;
  if (!appArgument) {
    const matrixRoot = resolve(import.meta.dirname, "../../kitchen/build/matrix/bun-cef");
    const candidates = [];
    // The matrix has one target directory beneath the variant. Do not recurse
    // into bundles or discover unrelated/stale apps elsewhere in build/.
    if (existsSync(matrixRoot)) {
      for (const target of readdirSync(matrixRoot, { withFileTypes: true })) {
        if (!target.isDirectory() || !/^dev-macos-(arm64|x64)$/.test(target.name)) continue;
        const targetRoot = join(matrixRoot, target.name);
        for (const entry of readdirSync(targetRoot, { withFileTypes: true })) {
          if (entry.isDirectory() && entry.name === "Electrobun Kitchen Sink (bun-cef)-dev.app") {
            candidates.push(join(targetRoot, entry.name));
          }
        }
      }
    }
    assert.equal(candidates.length, 1,
      `Expected exactly one built Bun CEF Kitchen app under ${matrixRoot}; found ${candidates.length}. Build it first, or pass an explicit .app / ELECTROBUN_KITCHEN_APP.`);
    appArgument = candidates[0];
  }
  const app = realpathSync(resolve(appArgument));
  assert.ok(app.endsWith(".app"), "Expected a Kitchen .app bundle");
  const resources = join(app, "Contents", "Resources");
  const version = JSON.parse(readFileSync(join(resources, "version.json"), "utf8"));
  const build = JSON.parse(readFileSync(join(resources, "build.json"), "utf8"));
  assert.ok(["bun", "cottontail"].includes(build.mainProcess), "This Kitchen fixture requires a JavaScript main process");
  assert.ok(build.availableRenderers?.includes("cef"), "Build Kitchen with CEF to exercise persistence");
  assert.match(version.identifier, /^sh\.blackboard\.electrobun-kitchen(?:\.[a-z0-9-]+)?$/);
  assert.ok(["dev", "canary", "stable"].includes(version.channel));
  const executable = join(app, "Contents", "MacOS", "launcher");
  assert.ok(existsSync(executable), "Kitchen launcher does not exist");

  // Preserve the origin across both app processes so localStorage, as well as
  // host-scoped cookies, must survive. The listener is released before launch.
  const listener = createServer();
  await new Promise((resolveListen, reject) => {
    listener.once("error", reject);
    listener.listen(0, "127.0.0.1", resolveListen);
  });
  const port = listener.address().port;
  await new Promise((resolveClose, reject) => listener.close(error => error ? reject(error) : resolveClose()));
  const runId = randomUUID();
  const profileRoot = join(homedir(), "Library", "Application Support", version.identifier, version.channel, "CEF");
  const ownedProfiles = ["a", "b"].map(part => join(profileRoot, `cef-regression-${part}-${runId}`));
  for (const profile of ownedProfiles) assert.ok(!existsSync(profile), "Restart fixture must begin with a new profile");

  async function runPhase(phase) {
    const env = { ...process.env };
    for (const name of ["AUTO_RUN", "AUTO_RUN_CATEGORY", "AUTO_RUN_WGPU", "AUTO_RUN_TEST_NAME"]) delete env[name];
    Object.assign(env, {
      AUTO_RUN_TEST_NAME: "macOS CEF persistent partitions preserve cookies",
      ELECTROBUN_CEF_TEST_RUN: runId,
      ELECTROBUN_CEF_TEST_PHASE: phase,
      ELECTROBUN_CEF_TEST_PORT: String(port),
    });
    const output = await new Promise((resolveRun, reject) => {
      const child = spawn(executable, [], { cwd: dirname(executable), env, detached: true, stdio: ["ignore", "pipe", "pipe"] });
      let output = "";
      let timedOut = false;
      let killTimer;
      const stop = signal => { try { process.kill(-child.pid, signal); } catch (error) { if (error.code !== "ESRCH") throw error; } };
      const timer = setTimeout(() => {
        timedOut = true;
        stop("SIGTERM");
        killTimer = setTimeout(() => stop("SIGKILL"), 5000);
      }, 120000);
      const append = chunk => { output = (output + chunk.toString()).slice(-2 * 1024 * 1024); };
      child.stdout.on("data", append);
      child.stderr.on("data", append);
      child.once("error", error => { clearTimeout(timer); clearTimeout(killTimer); reject(error); });
      child.once("close", (code, signal) => {
        clearTimeout(timer);
        clearTimeout(killTimer);
        if (timedOut || code !== 0) {
          // Ensure timed-out fixture descendants cannot keep profile locks.
          if (timedOut) stop("SIGKILL");
          reject(new Error(`CEF ${phase} failed (code=${code}, signal=${signal}, timeout=${timedOut}):\n${output}`));
        } else resolveRun(output);
      });
    });
    const marker = phase === "seed"
      ? "PASS: macOS CEF persistent partitions seeded for a mandatory second process"
      : "PASS: macOS CEF cookies and localStorage survived process restart in isolated persistent partitions";
    assert.ok(output.includes(marker), `CEF ${phase} did not execute the required assertion:\n${output}`);
    console.log(marker);
  }
  try {
    await runPhase("seed");
    for (const profile of ownedProfiles) assert.ok(existsSync(profile), `Persistent CEF profile was not created: ${basename(profile)}`);
    await runPhase("verify");
  } finally {
    // Only remove this invocation's exact, previously absent test partitions.
    // The application/default profile and unrelated partitions are untouched.
    for (const profile of ownedProfiles) {
      assert.equal(dirname(profile), profileRoot);
      assert.ok(basename(profile).endsWith(runId));
      await rm(profile, { recursive: true, force: true });
    }
  }
}
