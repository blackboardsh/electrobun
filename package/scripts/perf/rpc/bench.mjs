import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  appendFileSync, copyFileSync, lstatSync, mkdirSync, mkdtempSync, readFileSync,
  readdirSync, rmSync, writeFileSync,
} from "node:fs";
import { cpus, release, tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { parseArgs } from "node:util";
import { ZIG_VERSION } from "../../../src/shared/build-dependencies.ts";

const root = resolve(import.meta.dirname, "../../..");
const native = "src/hop/native";
const sdk = "src/sdks/zig";
const cases = { burst1: 64000, burst32: 64000, rapid1: 500, rapid32: 16000, delayed: 1, silent: 2 };
const fields = ["registrations", "cancellations", "deletions", "wallNs", "cpuNs",
  "interruptWakeups", "packageIdleWakeups", "timerCallbacks", "guestTimeouts", "contextSwitches"];

export function options(args) {
  const { values } = parseArgs({ args, options: {
    baseline: { type: "string" }, zig: { type: "string" }, samples: { type: "string", default: "5" },
  } });
  if (!values.baseline?.trim() || values.baseline.startsWith("-")) throw Error("Specify --baseline <local git commit>");
  if (!/^[1-9]\d?$/.test(values.samples)) throw Error("--samples must be 1 to 99 rounds per scenario");
  const zig = values.zig || process.env.ZIG_BINARY || process.env.ZIG || join(root, "vendors/zig/zig");
  return { baseline: values.baseline, rounds: Number(values.samples), zig: zig.includes("/") ? resolve(zig) : zig };
}

export function schedule(rounds) {
  const jobs = [];
  for (const scenario of Object.keys(cases)) {
    for (let round = 1; round <= rounds; round++) {
      const order = round % 2 ? ["baseline", "current"] : ["current", "baseline"];
      order.forEach((side, i) => jobs.push({ side, scenario, round, position: i + 1 }));
    }
  }
  return jobs;
}

export function parseSample(scenario, line) {
  const parts = line.trim().split(",");
  if (!Object.hasOwn(cases, scenario) || parts.length !== fields.length ||
      parts.some(s => !/^\d+$/.test(s) || !Number.isSafeInteger(Number(s)))) {
    throw Error("Malformed RPC sample for " + scenario);
  }
  const row = Object.fromEntries(fields.map((key, i) => [key, Number(parts[i])]));
  const silent = scenario === "silent";
  if (row.registrations !== cases[scenario] || row.cancellations !== (silent ? 0 : cases[scenario]) ||
      row.deletions !== Number(silent) || row.guestTimeouts !== Number(silent) ||
      row.timerCallbacks < row.guestTimeouts || !row.cpuNs || !row.wallNs) {
    throw Error("Unexpected work or missing measurement for " + scenario + ": " + line);
  }
  return row;
}

function median(values) {
  values.sort((a, b) => a - b);
  const i = Math.floor(values.length / 2);
  return values.length % 2 ? values[i] : (values[i - 1] + values[i]) / 2;
}

export function summarize(samples, rounds, side) {
  const expected = schedule(rounds).filter(job => job.side === side);
  if (!expected.length || samples.length !== expected.length ||
      expected.some((job, i) => Object.keys(job).some(k => samples[i]?.[k] !== job[k]))) {
    throw Error("Incomplete or misordered samples for " + side);
  }
  const summary = {};
  for (const scenario of Object.keys(cases)) {
    const rows = samples.filter(r => r.scenario === scenario);
    summary[scenario] = Object.fromEntries(fields.map(k => [k, median(rows.map(r => r[k]))]));
  }
  return summary;
}

function run(command, args, extra = {}) {
  return execFileSync(command, args, { cwd: root, stdio: ["ignore", "pipe", "inherit"],
    maxBuffer: 32 * 1024 * 1024, ...extra });
}
function git(...args) {
  return run("git", args, { env: { ...process.env, GIT_NO_LAZY_FETCH: "1" } });
}
function revision(ref) {
  return git("rev-parse", "--verify", "--end-of-options", ref + "^{commit}").toString().trim();
}

const sha = data => createHash("sha256").update(data).digest("hex");
function treeHash(dir) {
  const files = [];
  for (const path of readdirSync(dir, { recursive: true }).sort()) {
    const file = join(dir, path);
    const stat = lstatSync(file);
    if (stat.isDirectory()) continue;
    if (!stat.isFile()) throw Error("Expected regular source file: " + path);
    files.push([path, sha(readFileSync(file))]);
  }
  return sha(JSON.stringify(files));
}

function snapshot(path, destination) {
  const paths = git("ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", path);
  for (const relative of paths.toString().split("\0").filter(Boolean)) {
    const file = join(root, relative);
    const output = join(destination, relative);
    if (!lstatSync(file).isFile()) throw Error("Expected regular source file: " + relative);
    mkdirSync(dirname(output), { recursive: true });
    copyFileSync(file, output);
  }
}

// Both the old loop.post callback and the new Alarm callback enter here.
// Count actual scheduler invocations without inferring them from elapsed time.
export function instrument(source) {
  const entry = /^fn\s+checkRpc\s*\([^{]*\{/gm;
  if ([...source.matchAll(entry)].length !== 1) throw Error("Cannot instrument this RPC scheduler");
  return source.replace(entry, "$&\n    benchmarkTicks += 1;");
}

function benchmark({ baseline, rounds, zig }) {
  if (process.platform !== "darwin") throw Error("RPC benchmark requires macOS");
  const control = revision(baseline);
  const head = revision("HEAD");
  const version = run(zig, ["version"]).toString().trim();
  if (version !== ZIG_VERSION) throw Error(`Expected Zig ${ZIG_VERSION}, got ${version}`);
  const temp = mkdtempSync(join(tmpdir(), "spark-rpc-"));
  try {
    const deployment = run("sw_vers", ["-productVersion"]).toString().trim();
    const harness = join(temp, "harness");
    mkdirSync(harness);
    for (const name of ["bench.mjs", "benchmark.c", "bridge.zig.part"]) {
      copyFileSync(join(import.meta.dirname, name), join(harness, name));
    }
    snapshot(sdk, temp);
    const report = {
      suite: "rpc", schemaVersion: 1, date: new Date().toISOString(), rounds,
      platform: process.platform, arch: process.arch, kernel: release(), cpu: cpus()[0]?.model,
      macOS: deployment, zig: version, optimize: "ReleaseFast",
      workloadSha256: treeHash(harness), sdkSha256: treeHash(join(temp, sdk)),
      baseline: { revision: control }, current: { checkoutRevision: head },
    };
    for (const side of ["baseline", "current"]) {
      const dir = join(temp, side);
      mkdirSync(dir);
      if (side === "baseline") {
        const archive = git("archive", "--format=tar", control, "--", native);
        run("tar", ["-xf", "-", "-C", dir], { input: archive, stdio: ["pipe", "pipe", "inherit"] });
      } else snapshot(native, dir);

      const tree = join(dir, native);
      const views = join(tree, "views.zig");
      const src = readFileSync(views);
      report[side].sourceSha256 = treeHash(tree);
      report[side].viewsSha256 = sha(src);
      writeFileSync(views, instrument(src.toString()));
      appendFileSync(views, readFileSync(join(harness, "bridge.zig.part")));

      const obj = join(dir, "probe.o");
      const binary = join(dir, "probe");
      run(zig, ["build-obj", "-OReleaseFast", "-j1", "-femit-bin=" + obj, "--dep", "electrobun",
        "-Mroot=" + views, "-Melectrobun=" + join(temp, sdk, "electrobun.zig"), "-lc"], { cwd: dir });
      run("xcrun", ["clang", "-O2", "-mmacosx-version-min=" + deployment,
        "-Wall", "-Wextra", "-Werror", join(harness, "benchmark.c"), obj, "-framework", "CoreFoundation", "-o", binary]);
      report[side].binarySha256 = sha(readFileSync(binary));
      report[side].samples = [];
    }
    for (const job of schedule(rounds)) {
      const line = run(join(temp, job.side, "probe"), [job.scenario], { timeout: 45000 }).toString();
      report[job.side].samples.push({ ...job, ...parseSample(job.scenario, line) });
    }
    for (const side of ["baseline", "current"]) {
      report[side].medians = summarize(report[side].samples, rounds, side);
    }
    return report;
  } finally {
    rmSync(temp, { recursive: true, force: true });
  }
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
  console.log(JSON.stringify(benchmark(options(process.argv.slice(2))), null, 2));
}
