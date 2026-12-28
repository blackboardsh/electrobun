import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtemp, mkdir, readFile, rename, rm, writeFile } from "node:fs/promises";
import { machine, tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { ZIG_VERSION } from "../src/shared/build-dependencies.ts";
import { assertWindowsBinaryArchitecture } from "./windows-binary-architecture.mjs";
import { zigCompilerHostArchitecture } from "./zig-compiler-host.mjs";
import { assertCoreArchitectureResults, coreArchitectureFilterArgs, CORE_ARCHITECTURE_TESTS } from "./core-architecture-coverage.mjs";
import { fixtureOrigin, stagedWindowsPackage, stageWindowsFixtures, synchronizationFixtures, windowsTargets } from "./windows-core-fixtures.mjs";

const packageRoot = dirname(dirname(fileURLToPath(import.meta.url)));
const success = "PASS: contention=8000000 broadcast=4 idle-queue=1000";

export function coreTestsCompleted(stderr) {
  // Zig changes its summary when a platform-specific test is skipped. Require
  // a completed, nonempty passing suite; later leak/error output is not success.
  const summary = stderr.trimEnd().split(/\r?\n/).at(-1);
  return /^All [1-9][0-9]* tests passed\.$/.test(summary) ||
    /^[1-9][0-9]* passed; (?:0|[1-9][0-9]*) skipped; 0 failed\.$/.test(summary);
}

// Windows ARM runners must exercise both native execution and the x64
// emulation that exposed the parking handoff failure. Elsewhere use native.
export function synchronizationTargets({ platform = process.platform, processArch = process.arch,
  machine: hostMachine = machine(), env = process.env, target, queryWindowsArchitecture } = {}) {
  if (platform !== "win32") {
    assert.ok(!target || target === "native", "Non-Windows synchronization tests run the native target");
    return [{ target: "native", arch: processArch }];
  }
  const host = zigCompilerHostArchitecture({ platform, processArch, machine: hostMachine, env, queryWindowsArchitecture });
  const targets = host === "arm64" ? windowsTargets : windowsTargets.slice(1);
  if (!target) return targets;
  if (target === "native") return targets.slice(0, 1);
  const selected = targets.filter(candidate => candidate.target === target);
  assert.equal(selected.length, 1, `Target ${target} cannot run on this ${host} Windows host`);
  return selected;
}

class BuildInterrupted extends Error {
  constructor(signal) {
    super(`Native build interrupted by ${signal}`);
    this.signal = signal;
  }
}

// A mutex deadlock cannot reliably run its own timeout. Keep the watchdog in
// this separate process. Native Zig builds spawn their own compiler children,
// so put only those builds in a private process group for the deadline.
export function runSynchronizationProcess(command, args, directory, timeoutMs, { nativeBuild = false } = {}) {
  return new Promise((resolveResult, reject) => {
    const started = performance.now();
    const child = spawn(command, args, {
      cwd: directory, windowsHide: true, stdio: ["ignore", "pipe", "pipe"],
      detached: nativeBuild, env: nativeBuild ? { ...process.env, DESTDIR: undefined } : process.env,
    });
    let stdout = "", stderr = "", timedOut = false;
    const signals = nativeBuild && child.pid ? ["SIGINT", "SIGTERM", "SIGHUP"] : [];
    let interrupted, escalation;
    const signalGroup = signal => {
      try { process.kill(-child.pid, signal); }
      catch (error) { if (error.code !== "ESRCH") reject(error); }
    };
    const interrupt = signal => {
      if (interrupted) return signalGroup("SIGKILL");
      interrupted = new BuildInterrupted(signal);
      signalGroup(signal);
      // Bound shutdown even when a compiler ignores the signal and holds
      // the build's stdout or stderr pipe open.
      escalation = setTimeout(() => signalGroup("SIGKILL"), 1_000);
    };
    for (const signal of signals) process.on(signal, interrupt);
    const timeout = setTimeout(() => {
      timedOut = true;
      if (!nativeBuild || !child.pid) return child.kill("SIGKILL");
      signalGroup("SIGKILL");
    }, timeoutMs);
    const cleanup = () => {
      clearTimeout(timeout);
      clearTimeout(escalation);
      for (const signal of signals) process.off(signal, interrupt);
      // Descendants without inherited pipes can outlive a closed build.
      if (interrupted) signalGroup("SIGKILL");
    };
    child.stdout.on("data", bytes => { stdout += bytes; });
    child.stderr.on("data", bytes => { stderr += bytes; });
    child.once("error", error => { cleanup(); reject(interrupted ?? error); });
    child.once("close", (code, signal) => {
      cleanup();
      if (interrupted) return reject(interrupted);
      resolveResult({ code, signal, timedOut, elapsedMs: Math.round(performance.now() - started), stdout, stderr });
    });
  });
}

export function parseSynchronizationOptions(args, platform = process.platform) {
  // The real Core executable also includes the Insights persistence/integration
  // tests beyond the original queue tests. Its intentional
  // waits and durable file writes need a separate whole-suite budget. Keep the
  // focused synchronization adapter's deadline unchanged, and bound both.
  const options = { repetitions: platform === "win32" ? 100 : 10,
    coreRepetitions: 5, timeoutMs: 20_000, coreTimeoutMs: 120_000, compileTimeoutMs: 240_000 };
  const explicit = new Set();
  for (let index = 0; index < args.length; index++) {
    const option = args[index];
    if (option === "--negative-control") options.negativeControl = true;
    else if (option === "--architecture") {
      assert.ok(!options.architecture, "Duplicate --architecture option");
      options.architecture = true;
    } else {
      const key = { "--zig": "zig", "--target": "target", "--output-dir": "outputDirectory", "--repetitions": "repetitions",
        "--core-repetitions": "coreRepetitions", "--timeout-ms": "timeoutMs", "--core-timeout-ms": "coreTimeoutMs",
        "--compile-timeout-ms": "compileTimeoutMs" }[option];
      assert.ok(key && args[index + 1], `Unknown or incomplete option: ${option}`);
      options[key] = args[++index];
      explicit.add(key);
    }
  }
  for (const key of ["repetitions", "coreRepetitions", "timeoutMs", "coreTimeoutMs", "compileTimeoutMs"]) {
    options[key] = Number(options[key]);
    assert.ok(Number.isSafeInteger(options[key]) && options[key] > 0, `${key} must be a positive integer`);
  }
  if (options.architecture) {
    assert.ok(!options.negativeControl, "Architecture coverage cannot use the negative control");
    for (const key of ["target", "repetitions", "coreRepetitions", "timeoutMs", "coreTimeoutMs", "compileTimeoutMs"]) {
      assert.ok(!explicit.has(key), `Architecture coverage preserves the default ${key}`);
    }
  }
  return options;
}

export function synchronizationBuildArgs({ target, optimize, fixture }, directory, executable, coreFilters,
  implementation = join(packageRoot, "src", "core", "synchronization.zig")) {
  const moduleOptions = [`-O${optimize}`, ...(target === "native" ? [] : ["-target", target])];
  return fixture === "adapter"
    ? ["build-exe", `-femit-bin=${executable}`, "--cache-dir", join(directory, "cache"), ...moduleOptions,
      "--dep", "core_synchronization", `-Mroot=${join(packageRoot, "scripts", "core-synchronization-stress.zig")}`,
      ...moduleOptions, `-Mcore_synchronization=${implementation}`]
    : ["test", join(packageRoot, "src", "core", "main.zig"), "-cflags", "-std=c11", "--",
      join(packageRoot, "src", "core", "updater_spawn.c"), "-lc", "--test-no-exec", `-femit-bin=${executable}`,
      "--cache-dir", join(directory, "cache"), ...moduleOptions, ...coreFilters];
}

async function compileFixture(zig, item, directory, executable, coreFilters, implementation, options) {
  // Compiling Zig's build runner costs more on a fresh machine than it
  // saves on a single run. Use the incremental path for local repetitions.
  // CI keeps direct compilation until cross-job reuse is demonstrated.
  if (process.env.CI || item.target !== "native" || options.architecture || options.negativeControl) {
    const args = synchronizationBuildArgs(item, directory, executable, coreFilters, implementation);
    return runSynchronizationProcess(zig, args, directory, options.compileTimeoutMs);
  }

  // Let Zig track inputs in Core's normal build cache. Install into an empty
  // prefix even when --output-dir points at an earlier run's evidence.
  const prefix = await mkdtemp(join(directory, ".sync-build-"));
  try {
    const args = ["build", `sync-${item.fixture}`, `-Doptimize=${item.optimize}`, "--prefix", prefix, "--summary", "all"];
    const compiler = zig.includes("/") ? resolve(directory, zig) : zig;
    const build = await runSynchronizationProcess(compiler, args, join(packageRoot, "src", "core"),
      options.compileTimeoutMs, { nativeBuild: true });
    if (!build.timedOut && build.code === 0) await rename(join(prefix, item.fixture), executable);
    return build;
  } finally {
    await rm(prefix, { recursive: true, force: true });
  }
}

async function main() {
  const options = parseSynchronizationOptions(process.argv.slice(2));
  const coreFilters = options.architecture
    ? coreArchitectureFilterArgs(await readFile(join(packageRoot, "src", "core", "main.zig"), "utf8"))
    : [];
  const targets = synchronizationTargets({ target: options.target });
  const zig = options.zig || process.env.ZIG_BINARY || join(packageRoot, "vendors", "zig", process.platform === "win32" ? "zig.exe" : "zig");
  const directory = options.outputDirectory ? resolve(options.outputDirectory) : await mkdtemp(join(tmpdir(), "electrobun-core-sync-"));
  await mkdir(directory, { recursive: true });
  let implementation = join(packageRoot, "src", "core", "synchronization.zig");
  if (options.negativeControl) {
    implementation = join(directory, "original-synchronization.zig");
    await writeFile(implementation, 'const std = @import("std");\npub const Mutex = std.Io.Mutex;\npub const Condition = std.Io.Condition;\n');
  }

  const report = { targets, platform: process.platform, processArch: process.arch, machine: machine(),
    coverage: options.architecture ? "architecture" : "full",
    coreTests: options.architecture ? CORE_ARCHITECTURE_TESTS : null,
    negativeControl: Boolean(options.negativeControl), repetitions: options.repetitions, coreRepetitions: options.coreRepetitions,
    timeoutMs: options.timeoutMs, coreTimeoutMs: options.coreTimeoutMs,
    startedAt: new Date().toISOString(), builds: [], runs: [], status: "running" };
  const save = () => writeFile(join(directory, "results.json"), JSON.stringify(report, null, 2) + "\n");
  try {
    const version = await runSynchronizationProcess(zig, ["version"], directory, 10_000);
    assert.ok(!version.timedOut && version.code === 0, `Cannot read Zig version: ${version.stderr}`);
    assert.equal(version.stdout.trim(), ZIG_VERSION, "Use the pinned release compiler");
    report.zigVersion = version.stdout.trim();
    if (process.platform === "win32") assertWindowsBinaryArchitecture(zig, zigCompilerHostArchitecture());

    const prepared = options.architecture && process.platform === "win32"
      ? stagedWindowsPackage(process.env) : null;
    if (prepared) {
      assert.ok(targets.length === windowsTargets.length,
        "Staged architecture coverage requires native ARM64 Windows and x64 emulation");
      report.fixtureDigest = prepared.digest;
      await stageWindowsFixtures(prepared.directory, fixtureOrigin(packageRoot), report.fixtureDigest, directory);
      console.log("Verified staged Windows Core fixtures", report.fixtureDigest);
    }

    targetsLoop: for (const item of synchronizationFixtures(targets, options.negativeControl)) {
      const { target, arch, optimize, fixture, name } = item;
      const label = `${target} ${optimize} ${fixture}`;
      const executable = join(directory, name);
      if (!prepared) {
        console.log(`Building Core synchronization: ${label}`);
        const build = await compileFixture(zig, item, directory, executable, coreFilters, implementation, options);
        report.builds.push({ target, optimize, fixture, ...build });
        assert.ok(!build.timedOut && build.code === 0, `Compile ${label} failed: ${build.stderr || JSON.stringify(build)}`);
      }
      if (process.platform === "win32") assertWindowsBinaryArchitecture(executable, arch);
      const repetitions = fixture === "adapter" ? options.repetitions : options.coreRepetitions;
      const timeoutMs = fixture === "adapter" ? options.timeoutMs : options.coreTimeoutMs;
      console.log(`Running Core synchronization: ${label}, ${repetitions} fresh processes, ${timeoutMs}ms whole-process deadline`);
      for (let iteration = 1; iteration <= repetitions; iteration++) {
        const result = await runSynchronizationProcess(executable, [], directory, timeoutMs);
        report.runs.push({ target, optimize, fixture, iteration, ...result });
        await save();
        if (result.timedOut && options.negativeControl) {
          assert.ok(result.stderr.includes("BEGIN contention") && !result.stderr.includes(success),
            `Inconclusive negative-control timeout outside synchronization phases: ${result.stderr}`);
          report.status = "negative-control-reproduced";
          console.log(`Original synchronization hung: ${label}, iteration ${iteration}\n${result.stderr}`);
          break targetsLoop;
        }
        assert.ok(!result.timedOut, `${label} iteration ${iteration} exceeded its ${timeoutMs}ms whole-process deadline (possible synchronization deadlock): ${result.stderr}`);
        assert.equal(result.code, 0, `${label} iteration ${iteration}: ${result.stderr}`);
        if (fixture === "adapter") assert.ok(result.stderr.includes(success), `${label} did not complete all stress phases: ${result.stderr}`);
        else if (options.architecture) assertCoreArchitectureResults(result.stderr, target);
        else assert.ok(coreTestsCompleted(result.stderr), `${label} did not finish the Core tests: ${result.stderr}`);
      }
      console.log(`Passed ${repetitions} Core synchronization runs: ${label}`);
    }
    if (options.negativeControl) assert.equal(report.status, "negative-control-reproduced", "Original synchronization did not reproduce the hang on this host");
    else report.status = "passed";
  } catch (error) {
    report.status = "failed";
    report.error = error.message;
    throw error;
  } finally {
    report.completedAt = new Date().toISOString();
    await save();
    // Keep failure evidence even when check:release/test:vm was invoked without
    // an explicit output directory. Their final summaries omit the root cause.
    if (options.outputDirectory || report.status === "failed") console.log(`Core synchronization results: ${join(directory, "results.json")}`);
    else {
      // This is only the unique directory created above, never a caller path.
      assert.equal(dirname(resolve(directory)), resolve(tmpdir()));
      assert.ok(basename(directory).startsWith("electrobun-core-sync-"));
      await rm(directory, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
    }
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try { await main(); }
  catch (error) {
    if (!(error instanceof BuildInterrupted)) throw error;
    // Restore the CLI's normal signal exit after cleanup and report writing.
    process.kill(process.pid, error.signal);
  }
}
