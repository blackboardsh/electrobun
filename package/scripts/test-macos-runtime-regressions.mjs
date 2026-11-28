#!/usr/bin/env node

// Regressions for #461/#564 (helper startup) and #578 (watch memory/root scope).
// Exercise the actual pinned helper runtime and long-lived Hutch watcher. A
// successful probe does not prove that an intermittent bootstrap crash can
// never happen; any crash or timeout in this regression remains a failure.
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { selectHutchBinary } from "./hutch-launcher.mjs";
import { parseHutchPragma } from "./verify-release-toolchain.mjs";

if (process.platform !== "darwin") {
  console.log("SKIP: macOS runtime regressions require macOS.");
  process.exit(0);
}

const packageDir = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const devkit = resolve(process.env.HUTCH_ELECTROBUN_DEVKIT_ROOT || join(packageDir, "dist"));
const manifest = JSON.parse(readFileSync(join(devkit, "native-devkit.json"), "utf8"));
assert.equal(manifest.target.os, "macos");
assert.equal(manifest.target.arch, process.arch, "Run natively with the matching macOS devkit");
const pragma = readFileSync(join(packageDir, "hutch.config.ts"), "utf8").split(/\r?\n/)[0];
const pins = parseHutchPragma(pragma);
const hutch = selectHutchBinary();
const integerOption = (name, fallback, minimum) => {
  const value = Number(process.env[name] ?? fallback);
  assert(Number.isInteger(value) && value >= minimum, `${name} must be an integer >= ${minimum}`);
  return value;
};
const startupRounds = integerOption("ELECTROBUN_MACOS_STARTUP_ROUNDS", 8, 1);
const watchRounds = integerOption("ELECTROBUN_MACOS_WATCH_ROUNDS", 12, 8);
const timeoutMs = integerOption("ELECTROBUN_MACOS_RUNTIME_TIMEOUT_MS", 120_000, 1000);
const root = mkdtempSync(join(tmpdir(), "electrobun-macos-runtime-"));
const project = join(root, "project");
const memoryProbe = join(root, "macos-process-memory");
const environment = {
  ...process.env,
  HUTCH_RUNTIME: "cottontail",
  HUTCH_NO_UPDATE_CHECK: "1",
  HUTCH_ELECTROBUN_DEVKIT_ROOT: devkit,
  ELECTROBUN_EXPECTED_HELPER_VERSION: pins.cottontail,
};
const delay = (ms) => new Promise(resolve => setTimeout(resolve, ms));
let watcher;
let passed = false;
const active = new Set();

// These are process-group leaders owned by this test. Kill the group rather
// than leaving a stuck helper or a launched test application behind.
function signalGroup(child, signal) {
  if (!child?.pid) return;
  try { process.kill(-child.pid, signal); } catch (error) {
    if (error.code !== "ESRCH") throw error;
  }
}

function launch(args) {
  const child = spawn(hutch, args, {
    cwd: project, env: environment, detached: true,
    stdio: ["ignore", "pipe", "pipe"],
  });
  const state = { child, stdout: "", stderr: "", closed: false, error: null };
  active.add(state);
  child.stdout.on("data", data => { state.stdout = (state.stdout + data).slice(-1_048_576); });
  child.stderr.on("data", data => { state.stderr = (state.stderr + data).slice(-1_048_576); });
  child.on("error", error => { state.error = error; });
  child.on("close", () => { state.closed = true; });
  return state;
}

function diagnostics(state) {
  return `${state.stdout}\n${state.stderr}`;
}

async function stop(state) {
  if (!state) return;
  signalGroup(state.child, "SIGTERM");
  const deadline = Date.now() + 3000;
  while (!state.closed && Date.now() < deadline) await delay(25);
  // A launcher may exit before a child with inherited pipes does.
  signalGroup(state.child, "SIGKILL");
  active.delete(state);
}

for (const [signal, code] of [["SIGINT", 130], ["SIGTERM", 143]]) {
  process.once(signal, async () => {
    await Promise.all([...active].map(state => stop(state)));
    process.exit(code);
  });
}

async function run(args) {
  const state = launch(args);
  const deadline = Date.now() + timeoutMs;
  try {
    while (!state.closed && !state.error && Date.now() < deadline) await delay(10);
    assert(!state.error, `Could not start ${args.join(" ")}: ${state.error}`);
    assert(state.closed, `Timed out: ${args.join(" ")}\n${diagnostics(state)}`);
    assert.equal(state.child.signalCode, null, `${args.join(" ")} crashed\n${diagnostics(state)}`);
    assert.equal(state.child.exitCode, 0, `${args.join(" ")} failed\n${diagnostics(state)}`);
    return state.stdout;
  } finally {
    await stop(state);
  }
}

function readyGenerations() {
  return [...watcher.stdout.matchAll(/^ELECTROBUN_WATCH_READY=(\d+)$/gm)].map(match => Number(match[1]));
}

async function waitForGeneration(generation) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    assert(!watcher.error && !watcher.closed, `Watcher exited before generation ${generation}\n${diagnostics(watcher)}`);
    const generations = readyGenerations();
    if (generations.at(-1) === generation) {
      assert.deepEqual(generations, Array.from({ length: generation + 1 }, (_, i) => i),
        `Unexpected duplicate or skipped rebuild\n${diagnostics(watcher)}`);
      // Sample the persistent engine after the build and child startup settle.
      await delay(400);
      return;
    }
    await delay(25);
  }
  throw new Error(`Timed out waiting for watch generation ${generation}\n${diagnostics(watcher)}`);
}

function watcherEngine() {
  // Read only executable names, never arbitrary user process arguments.
  const result = spawnSync("ps", ["-axo", "pid=,ppid=,rss=,comm="], { encoding: "utf8", timeout: 15_000 });
  assert.equal(result.status, 0, `Could not identify watcher engine: ${result.error || result.stderr}`);
  const rows = result.stdout.split("\n").flatMap(line => {
    const match = line.trim().match(/^(\d+)\s+(\d+)\s+(\d+)\s+(.+)$/);
    return match ? [{ pid: Number(match[1]), ppid: Number(match[2]), rssKiB: Number(match[3]), executable: match[4] }] : [];
  });
  const descendants = new Set([watcher.child.pid]);
  let changed;
  do {
    changed = false;
    for (const row of rows) if (descendants.has(row.ppid) && !descendants.has(row.pid)) {
      descendants.add(row.pid); changed = true;
    }
  } while (changed);
  const engines = rows.filter(row => descendants.has(row.pid) && basename(row.executable) === "hutch-engine");
  assert.equal(engines.length, 1, `Expected one persistent Hutch engine, found ${JSON.stringify(engines)}`);
  return engines[0];
}

function watcherMemory(engine) {
  const memory = spawnSync(memoryProbe, [String(engine.pid)], { encoding: "utf8", timeout: 15_000 });
  assert.equal(memory.status, 0, `Could not read watcher footprint: ${memory.error || memory.stderr}`);
  return { ...engine, ...JSON.parse(memory.stdout) };
}

function writeGeneration(generation) {
  const next = join(root, "main-next.ts");
  writeFileSync(next, `import { payloads } from "./payloads";
if (payloads.length !== 32 || payloads.some(value => value.length < 16000)) throw new Error("Incomplete fixture bundle");
console.log("ELECTROBUN_WATCH_READY=${generation}");
setInterval(() => {}, 1000);
`);
  // The watcher must see one completed source update, not the interval
  // between truncating a file and writing its replacement contents.
  renameSync(next, join(project, "src", "main.ts"));
}

try {
  const compile = spawnSync("xcrun", ["clang", "-Wall", "-Wextra", "-Werror", "-O2",
    join(packageDir, "scripts", "fixtures", "macos-process-memory.c"), "-o", memoryProbe],
    { encoding: "utf8", timeout: 30_000 });
  assert.equal(compile.status, 0, `Could not compile process-memory sampler: ${compile.error || compile.stderr}`);
  mkdirSync(join(project, "src"), { recursive: true });
  writeFileSync(join(project, "hutch.config.ts"), `${pragma}\nexport default { electrobun: { version: ${JSON.stringify(manifest.product.version)} } };\n`);
  writeFileSync(join(project, "electrobun.config.ts"), `
if (process.versions.cottontail !== process.env.ELECTROBUN_EXPECTED_HELPER_VERSION) {
  throw new Error("Configuration did not run in the pinned Cottontail runtime: " + JSON.stringify(process.versions));
}
export default {
  app: { name: "RuntimeRegression", identifier: "dev.electrobun.runtime-regression", version: "0.0.1" },
  build: { mainProcess: "bun", bun: { entrypoint: "src/main.ts" }, mac: { bundleCEF: false, bundleWGPU: false } },
};
`);
  // Keep a nontrivial source graph in each build so this exercises build
  // ownership, not only an empty watcher polling an unchanged directory.
  const imports = [];
  for (let i = 0; i < 32; i++) {
    writeFileSync(join(project, "src", `payload-${i}.ts`), `export default ${JSON.stringify(`${i}:`.padEnd(16384, "payload"))};\n`);
    imports.push(`import p${i} from "./payload-${i}";`);
  }
  writeFileSync(join(project, "src", "payloads.ts"), `${imports.join("\n")}\nexport const payloads = [${imports.map((_, i) => `p${i}`).join(",")}];\n`);
  writeGeneration(0);

  const provenance = await run(["-e", `console.log("RUNTIME=" + JSON.stringify({ version: process.versions.cottontail, arch: process.arch }))`]);
  const runtime = JSON.parse(provenance.match(/^RUNTIME=(.+)$/m)?.[1] || "null");
  assert.deepEqual(runtime, { version: pins.cottontail, arch: process.arch });
  console.log(`macOS runtime regression: ${JSON.stringify({ arch: process.arch, helper: runtime.version, devkit: manifest.product.version, startupRounds, watchRounds })}`);

  for (let i = 0; i < startupRounds; i++) {
    const config = JSON.parse(await run(["electrobun", "config", "--env=dev"]));
    assert.equal(config.app.identifier, "dev.electrobun.runtime-regression");
    assert.equal(config.build.mainProcess, "bun");
    if ((i + 1) % 8 === 0) console.log(`Configuration startup ${i + 1}/${startupRounds} passed.`);
  }
  console.log(`${startupRounds} fresh Cottontail configuration startups passed.`);

  watcher = launch(["electrobun", "dev", "--watch"]);
  await waitForGeneration(0);
  const initialEngine = watcherMemory(watcherEngine());
  writeFileSync(join(root, "outside-project.txt"), "An unrelated sibling must not rebuild the application.\n");
  await delay(1500);
  assert.deepEqual(readyGenerations(), [0], "A sibling outside the app triggered a rebuild");
  assert(!watcher.stdout.includes("Change detected"), `A sibling outside the app triggered a watch change\n${diagnostics(watcher)}`);

  const samples = [];
  for (let generation = 1; generation <= watchRounds + 4; generation++) {
    writeGeneration(generation);
    await waitForGeneration(generation);
    const engine = watcherMemory(initialEngine);
    assert.equal(engine.startTime, initialEngine.startTime, "Watcher restarted instead of retaining its process across rebuilds");
    if (generation > 4) samples.push({ footprintBytes: engine.footprintBytes, residentBytes: engine.residentBytes });
    if (generation % 4 === 0) console.log(`Watch generation ${generation}: Hutch engine footprint ${(engine.footprintBytes / 1048576).toFixed(1)} MiB, RSS ${(engine.residentBytes / 1048576).toFixed(1)} MiB.`);
  }
  const average = values => values.reduce((sum, value) => sum + value, 0) / values.length;
  // macOS RSS includes reclaimable clean pages retained by malloc. Its
  // growth alone is not a leak: use the kernel's physical-footprint ledger
  // (including compressed memory), retaining RSS only for diagnostics.
  const footprint = samples.map(sample => sample.footprintBytes);
  const first = average(footprint.slice(0, 4));
  const last = average(footprint.slice(-4));
  const meanIndex = (samples.length - 1) / 2;
  const meanFootprint = average(footprint);
  const slope = footprint.reduce((sum, bytes, i) => sum + (i - meanIndex) * (bytes - meanFootprint), 0) /
    samples.reduce((sum, _, i) => sum + (i - meanIndex) ** 2, 0);
  const summary = { pid: initialEngine.pid, rounds: samples.length, samples, growthMiB: (last - first) / 1048576, slopeMiBPerRebuild: slope / 1048576 };
  console.log(`ELECTROBUN_WATCH_MEMORY=${JSON.stringify(summary)}`);
  assert(last - first < 64 * 1048576, `Watcher retained at least 64 MiB after warmup: ${JSON.stringify(summary)}`);
  assert(slope < 2 * 1048576, `Watcher footprint grows by at least 2 MiB per rebuild: ${JSON.stringify(summary)}`);
  console.log(`Watch regression passed: ${watchRounds + 4} rebuilds, stable engine, bounded footprint, unrelated sibling ignored.`);
  passed = true;
} finally {
  await stop(watcher);
  if (passed) rmSync(root, { recursive: true, force: true });
  else {
    if (watcher) writeFileSync(join(root, "watch.log"), diagnostics(watcher));
    console.error(`Runtime regression fixture retained at ${root}`);
  }
}
