// Manual Actions driver. Run the checked-out harness against pinned public kits.
// Never evaluate a tag as source or accept a URL from the dispatch form.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { appendFileSync, createReadStream, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseStrictSemVer } from "../../../src/shared/strict-semver.js";
import { ARTIFACT_INDEX_FILENAME, ARTIFACT_INDEX_SCHEMA_VERSION } from "../../create-artifact-index.mjs";
import { verifyArchitectureDevkit } from "../../verify-architecture-devkit.mjs";
import { systemTarBinary } from "../../windows-tar.mjs";

const hosts = {
  darwin: {key: "macos", os: "macos", asset: "darwin"},
  linux: {key: "linux", os: "linux", asset: "linux"},
  win32: {key: "windows", os: "win", asset: "win"},
};

function beta(version) {
  const parsed = parseStrictSemVer(version);
  assert.ok(parsed && !parsed.build && /^beta\.\d+$/.test(parsed.prerelease),
    "Use a published beta version such as 2.0.9-beta.55");
  return version;
}

export function plan(env, platform = process.platform, arch = process.arch) {
  const host = hosts[platform];
  assert.ok(host && ["x64", "arm64"].includes(arch));
  const target = host.key + "-" + arch;
  assert.equal(env.STUDIO_TARGET, target, "Use native Node for the requested target");
  const candidate = beta(env.STUDIO_VERSION);
  const baseline = env.STUDIO_BASELINE ? beta(env.STUDIO_BASELINE) : undefined;
  const {STUDIO_CPU: cpu, STUDIO_SAMPLES: requested, STUDIO_WORKLOAD: workload} = env;
  const controls = requested === "4+controls";
  if (controls) {
    assert.ok(baseline, "4+controls requires a published studio_baseline");
    assert.notEqual(workload, "idle", "Six long idle runs exceed the job limit. Use startup for short idle calibration");
  }
  const samples = controls ? "4" : requested;
  assert.ok(["true", "false"].includes(cpu) && ["2", "4", "8"].includes(samples), "Invalid Studio settings");
  const flags = {
    startup: ["--idle-seconds", "5"], idle: ["--idle-seconds", "60"],
    input: ["--input"], editor: ["--editor"],
    "metal-input": ["--input", "--metal-timing"], "metal-editor": ["--editor", "--metal-timing"],
  };
  assert.ok(workload === "all" || Object.hasOwn(flags, workload), "Unknown Studio workload");
  if (workload.startsWith("metal-")) assert.ok(platform === "darwin" && cpu === "false", "Metal requires macOS and automatic rendering");
  const workloads = workload === "all" ? ["startup", "input", "editor"] : [workload];
  const jobs = workloads.map(name => ({
    name, args: ["--suite", "app", "--samples", samples, "--mode", "both", "--order", "abba",
      ...(cpu === "true" ? ["--cpu"] : []), ...flags[name]],
  }));
  return {candidate, baseline, target, platform, arch, jobs, ...(controls && {controls: 5})};
}

function download(url, path, limit) {
  execFileSync("curl", ["--disable", "--fail", "--show-error", "--silent", "--location", "--proto", "=https",
    "--retry", "4", "--max-time", "120", "--max-filesize", String(limit), "--output", path, url], {stdio: "inherit"});
}

export function releaseUrls(version, platform, arch) {
  const release = "https://github.com/blackboardsh/electrobun/releases/download/v" + beta(version);
  return {indexUrl: release + "/" + ARTIFACT_INDEX_FILENAME,
    url: release + "/electrobun-core-" + hosts[platform].asset + "-" + arch + ".tar.gz"};
}

export async function stage(work, version, {target, platform, arch}, get = download) {
  const expected = releaseUrls(version, platform, arch);
  const {indexUrl} = expected;
  const root = join(work, version);
  const path = join(root, ARTIFACT_INDEX_FILENAME);
  mkdirSync(root);
  get(indexUrl, path, 1024 * 1024);
  assert.ok(statSync(path).size <= 1024 * 1024, "Oversized release index");
  const bytes = readFileSync(path);
  const index = JSON.parse(bytes);
  assert.equal(index.schemaVersion, ARTIFACT_INDEX_SCHEMA_VERSION);
  assert.deepEqual(index.product, {name: "electrobun", version});
  assert.deepEqual(index.devkit, {manifest: "native-devkit.json", schemaVersion: 1});
  const selected = index.platforms[target];
  assert.deepEqual(selected.target, {os: hosts[platform].os, arch}, "Incorrect release target");
  const {url, size, sha256} = selected.core;
  assert.equal(url, expected.url, "Unexpected release archive URL");
  assert.ok(Number.isSafeInteger(size) && size > 0 && size <= 512 * 1024 * 1024, "Invalid archive size");
  assert.match(sha256, /^[0-9a-f]{64}$/);
  const archive = join(root, "core.tar.gz");
  get(url, archive, size);
  assert.equal(statSync(archive).size, size, "Release archive size mismatch");
  const hash = createHash("sha256");
  for await (const chunk of createReadStream(archive)) hash.update(chunk);
  assert.equal(hash.digest("hex"), sha256, "Release archive SHA-256 mismatch");

  // The published version can differ from package/package.json in this checkout.
  const kit = join(root, "kit");
  const packageJsonPath = join(root, "product.json");
  writeFileSync(packageJsonPath, JSON.stringify(index.product));
  mkdirSync(kit);
  execFileSync(systemTarBinary(), ["-xzf", archive, "-C", kit], {timeout: 120_000});
  const {manifest} = verifyArchitectureDevkit(kit, {platform, arch, packageJsonPath});
  assert.deepEqual(manifest.abi, index.abi);
  return {kit, receipt: {version, indexUrl, indexSha256: createHash("sha256").update(bytes).digest("hex"), url, size, sha256}};
}

// A hosted target label alone does not identify a machine. Dedicated local
// runners can opt into a stable display, power and hardware profile.
export function runnerLabel(target, env) {
  if (env.GITHUB_ACTIONS === "true" || env.GITHUB_RUN_ID) {
    assert.match(env.GITHUB_RUN_ID ?? "", /^[1-9]\d*$/);
    assert.match(env.GITHUB_RUN_ATTEMPT ?? "", /^[1-9]\d*$/);
    return [target, env.GITHUB_RUN_ID, env.GITHUB_RUN_ATTEMPT].join("-");
  }
  return target + "-local-" + (env.STUDIO_RUNNER?.trim() || randomUUID());
}

export async function measure(config, results, {prepare = stage, run = execFileSync, summary} = {}) {
  mkdirSync(results);
  const work = mkdtempSync(join(tmpdir(), "studio-kits-"));
  try {
    const kits = new Map();
    for (const version of [config.candidate, config.baseline]) {
      if (version && !kits.has(version)) kits.set(version, await prepare(work, version, config));
    }
    const releases = [...kits.values()].map(({receipt}) => receipt);
    writeFileSync(join(results, "releases.json"), JSON.stringify({...config, releases}, null, 2));
    if (config.platform === "darwin" && config.jobs.some(job => job.args.includes("--input"))) {
      // Deliberately park the input view in a separate untimed launch.
      run("python3", ["-B", join(import.meta.dirname, "test_mac_input.py")], {
        env: {...process.env, STUDIO_MAC_ROUTING_KIT: kits.get(config.candidate).kit}, stdio: "inherit",
      });
    }
    const script = resolve(import.meta.dirname, "../run.mjs");
    const runner = runnerLabel(config.target, process.env);
    for (const {name, args} of config.jobs) {
      // Each invocation rebuilds its own two apps and runs its own warmups.
      // Share the verified kits, never a launch or a measured frame.
      function sample(version, file) {
        const command = [script, ...args, "--runner", runner, "--devkit", kits.get(version).kit];
        if (config.baseline) command.push("--baseline-devkit", kits.get(config.baseline).kit);
        if (config.controls) command.push("--paired-history", join(work, name + ".jsonl"));
        const output = run(process.execPath, command, {stdio: ["ignore", "pipe", "inherit"], maxBuffer: 64 * 1024 * 1024});
        const report = JSON.parse(output);
        assert.equal(report.devkitVersion, version);
        assert.equal(report.baseline?.devkitVersion, config.baseline);
        writeFileSync(join(results, file + ".json"), output);
        return report;
      }
      for (let i = 1; i <= (config.controls ?? 0); i++) {
        const check = sample(config.baseline, name + "-control-" + i);
        assert.ok(check.pairing.control, "The baseline apps must have identical binary fingerprints");
      }
      const report = sample(config.candidate, name);
      if (config.controls) assert.equal(report.pairedComparison.priorControls, config.controls,
        "Expected five distinct controls matching the candidate's baseline and measurement profile");
      if (summary) {
        const rows = Object.keys({...report.metrics, ...report.balancedDeltas}).map(key => {
          const delta = report.balancedDeltas?.[key];
          return `| ${key} | ${report.metrics[key] ?? "—"} | ${delta?.median ?? "—"} | ${delta?.mad ?? "—"} | ${delta?.blocks ?? "—"} |`;
        });
        appendFileSync(summary, [`### ${config.target} · ${name} · ${config.candidate}`,
          config.baseline ? `Balanced deltas are candidate minus ${config.baseline}.` : "Single published kit.",
          ...(config.controls ? [`Matched ${config.controls} controls. Advisory alerts — ${report.pairedComparison.alerts.join(", ") || "none"}. See JSON for each metric's eligibility and threshold.`] : []),
          "", "| Metric | Candidate median | Balanced delta | Delta MAD | Blocks |", "|---|---:|---:|---:|---:|", ...rows, "", ""].join("\n"));
      }
    }
  } finally {
    rmSync(work, {recursive: true, force: true, maxRetries: 5});
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  await measure(plan(process.env), resolve("studio-results"), {summary: process.env.GITHUB_STEP_SUMMARY});
}
