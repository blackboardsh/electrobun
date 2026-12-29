#!/usr/bin/env node

import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { statSync, appendFileSync, cpSync, existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { setTimeout as delay } from "node:timers/promises";
import { selectHutchBinary } from "./hutch-launcher.mjs";

// Run after the package build. This uses its real SDK, core and native wrapper;
// a stale devkit fails rather than silently substituting published binaries.
const packageRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const devkit = resolve(process.env.HUTCH_ELECTROBUN_DEVKIT_ROOT || join(packageRoot, "dist"));
assert.ok(existsSync(join(devkit, "native-devkit.json")), `Build the local Electrobun devkit first: ${devkit}`);
const version = JSON.parse(readFileSync(join(packageRoot, "package.json"), "utf8")).version;
const pragma = readFileSync(join(packageRoot, "hutch.config.ts"), "utf8").split(/\r?\n/, 1)[0];
assert.match(pragma, /^\/\/ @hutch cli=\S+ cottontail=\S+$/);
const mains = (process.env.ELECTROBUN_NATIVE_RPC_MAINS || "bun,cottontail").split(",");
assert.ok(mains.length > 0 && mains.every(main => ["bun", "bun-aot", "cottontail"].includes(main)));
const renderers = (process.env.ELECTROBUN_NATIVE_RPC_RENDERERS || "native,cef").split(",");
assert.ok(renderers.length > 0 && renderers.every(renderer => ["native", "cef"].includes(renderer)));
const root = mkdtempSync(join(tmpdir(), "electrobun-native-rpc-"));
const buildTimeout = 180_000;
const runTimeout = 100_000;
let success = false;

function launch(command, args, { cwd, env, log, timeout }) {
  const child = spawn(command, args, {
    cwd, env, stdio: ["ignore", "pipe", "pipe"], detached: process.platform !== "win32",
  });
  let finished = false;
  let status;
  let failure;
  let timer;
  const stop = () => {
    if (finished) return;
    if (process.platform === "win32") {
      spawnSync("taskkill", ["/PID", String(child.pid), "/T", "/F"], { stdio: "ignore", timeout: 10_000 });
    } else {
      try { process.kill(-child.pid, "SIGKILL"); } catch (error) { if (error.code !== "ESRCH") throw error; }
    }
  };
  const exited = new Promise(resolveExit => {
    child.once("error", error => { failure = error; finished = true; clearTimeout(timer); resolveExit(); });
    child.once("exit", (code, signal) => { status = code ?? signal; finished = true; clearTimeout(timer); resolveExit(); });
  });
  for (const stream of [child.stdout, child.stderr]) stream.on("data", chunk => appendFileSync(log, chunk));
  timer = setTimeout(() => { failure = new Error(`Timed out after ${timeout} ms: ${command}`); stop(); }, timeout);
  return {
    child, exited, stop,
    get finished() { return finished; },
    check() {
      if (failure) throw failure;
      if (finished) assert.equal(status, 0, `${command} exited with ${status}; see ${log}`);
    },
  };
}

function findLauncher(directory) {
  const candidates = [];
  const visit = (root, depth) => {
    if (depth > 6) return;
    for (const entry of readdirSync(root, { withFileTypes: true })) {
      if (entry.isDirectory()) visit(join(root, entry.name), depth + 1);
      else if (entry.isFile() && entry.name === (process.platform === "win32" ? "launcher.exe" : "launcher")) candidates.push(join(root, entry.name));
    }
  };
  visit(directory, 0);
  assert.equal(candidates.length, 1, `Expected one fixture launcher, found ${candidates.length} in ${directory}`);
  return candidates[0];
}

function assertNoMacListeners(pid) {
  if (process.platform !== "darwin") return;
  process.kill(pid, 0); // A vanished process is not evidence of no listener.
  // Check the actual host process as well as the core's own diagnostics. The
  // fixture never starts an application server or browser debugging listener.
  const result = spawnSync("/usr/sbin/lsof", ["-nP", "-a", "-p", String(pid), "-iTCP", "-sTCP:LISTEN"], { encoding: "utf8", timeout: 10_000 });
  if (result.error) throw result.error;
  assert.equal(result.status, 1, `Native-only host unexpectedly owns a TCP listener: ${result.stdout}\n${result.stderr}`);
  assert.equal(result.stdout.trim(), "");
}

console.log(`[native-rpc] Diagnostics: ${root}`);
try {
  assert.deepEqual(mains, ["bun", "bun-aot"]);
  for (const renderer of renderers) {
  const projects = [];
  for (const main of mains) {
    const label = `${main}-${renderer}`;
    const project = join(root, label);
    cpSync(join(packageRoot, "test-apps", "native-rpc"), project, { recursive: true });
    const configPath = join(project, "hutch.config.ts");
    writeFileSync(configPath, readFileSync(configPath, "utf8").replace(/^\/\/ @hutch[^\r\n]*$/m, pragma));
    const resultPath = join(project, "result.json");
    const environment = {
      ...process.env,
      HUTCH_ELECTROBUN_DEVKIT_ROOT: devkit,
      HUTCH_NO_UPDATE_CHECK: "1",
      ELECTROBUN_CEF_REMOTE_DEBUGGING_PORT: "0",
      ELECTROBUN_NATIVE_RPC_SDK_VERSION: version,
      ELECTROBUN_NATIVE_RPC_RENDERER: renderer,
      ELECTROBUN_NATIVE_RPC_MAIN: main === "bun-aot" ? "bun" : main,
      ELECTROBUN_NATIVE_RPC_AOT: main === "bun-aot" ? "1" : "0",
      ELECTROBUN_NATIVE_RPC_NAME: `NativeRpc-${randomBytes(6).toString("hex")}`,
      ELECTROBUN_NATIVE_RPC_RESULT: resultPath,
    };
    console.log(`[native-rpc] Build ${label}`);
    const beforeBuild = Date.now();
    const build = launch(selectHutchBinary(), ["electrobun", "build", "--env=dev", "--no-inspect"], {
      cwd: project, env: environment, log: join(project, "build.log"), timeout: buildTimeout,
    });
    await build.exited;
    build.check();
    const launcher = findLauncher(join(project, "build"));
    console.log(`[native-rpc] Run ${label} (${basename(launcher)})`);
    const bun = join(dirname(launcher), process.platform === 'win32' ? 'bun.exe' : 'bun');
    const buildMs = Date.now() - beforeBuild;
    console.log("BUNDLE29", JSON.stringify({ label, renderer, main, bytes: statSync(bun).size, buildMs }));
    projects.push({ label, project, main, resultPath, environment, launcher });
  }
  const start = process.platform === "win32" ? renderer === "native" ? -10 : -2 : -1;
  for (let trial = start; trial < 8; trial++) {
  for (const {label, project, main, resultPath, environment, launcher} of (trial % 2 ? [...projects].reverse() : projects)) {
    for (const f of [resultPath, resultPath+".finish"]) rmSync(f, { force: true });
    const delayed = start < -1 && trial === start;
    appendFileSync(join(project, "app.log"),"\ntrial "+trial+" "+label+"\n");
    const started = Date.now();
    const app = launch(launcher, [], {
      cwd: dirname(launcher), env: delayed ? { ...environment, EB_CONTROL_DELAY: "1" } : environment, log: join(project, "app.log"), timeout: runTimeout,
    });
    try {
      while (!existsSync(resultPath)) {
        app.check();
        assert.equal(app.finished, false, `Fixture exited without a result; see ${join(project, "app.log")}`);
        await delay(50);
      }
      const result = JSON.parse(readFileSync(resultPath, "utf8"));
      assert.equal(result.ok, true, `${label}: ${result.message ?? "fixture failed"}`);
      assert.deepEqual(result.completed, [0, 1, 2], "Initial page, navigation, and recreated view must all complete");
      assert.equal(result.renderer, renderer);
      if (main !== "cottontail") assert.equal(result.standalone, main === "bun-aot", label + " used the wrong Bun runtime mode");
      assert.equal(result.debug.socketListenerStarted, false);
      assert.equal(result.debug.socketPort, 0);
      assert.equal(result.debug.connections, 0);
      assert.ok(Number.isSafeInteger(result.pid) && result.pid > 0);
      assertNoMacListeners(result.pid);
      const { workerTime, windowTime, pageTime, firstComplete, rss } = result.timers;
      if (delayed) {
        console.log("QUEUED29", label, "worker start", workerTime - started, "window done", windowTime - started);
        assert.ok(windowTime - workerTime > 250, "worker must be blocked on UI for the delayed pump control");
      }
      assert.ok(rss > 0 && pageTime > 0 && firstComplete > 0);
      console.log("SAMPLE29", JSON.stringify({ label, trial, main, renderer, rss, worker: workerTime-started, window: windowTime-started, page: pageTime-started, handshake: firstComplete-started }));
      writeFileSync(`${resultPath}.finish`, "finish\n");
      await app.exited;
      app.check();
      console.log(`[native-rpc] PASS ${label}: native bidirectional RPC, queue, errors, Unicode payload, lifecycle, no listener`);
    } finally {
      if (!app.finished) { app.stop(); await app.exited; }
    }
  }
  }
  }
  success = true;
} finally {
  if (success && process.env.ELECTROBUN_NATIVE_RPC_KEEP !== "1") rmSync(root, { recursive: true, force: true });
  else console.log(`[native-rpc] Preserved diagnostics: ${root}`);
}
