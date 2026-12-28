import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { parseArgs } from "node:util";

const batches = 100_000;
const dir = import.meta.dirname;
const root = resolve(dir, "../../..");

export function sampleCount(text) {
  if (!/^(?:[1-9]\d?|100)$/.test(text)) throw Error("--samples must be an integer from 1 to 100");
  return Number(text);
}

export function summarize(output, count) {
  const lines = output.trim().split(/\r?\n/);
  if (lines.length !== count) throw Error("Incomplete binding sample pairs");
  const pairs = lines.map((line, index) => {
    const fields = line.split(",");
    if (fields.length !== 4 || fields[0] !== String(index) || fields[1] !== String(batches) ||
        fields.slice(2).some(s => !/^[1-9]\d*$/.test(s) || !Number.isSafeInteger(Number(s)))) {
      throw Error("Invalid binding pair " + index);
    }
    return { first: index % 2 ? "temporary" : "owned", ownedNs: Number(fields[2]), temporaryNs: Number(fields[3]) };
  });
  function median(select) {
    const values = pairs.map(select).sort((a, b) => a - b);
    return (values[Math.floor((count - 1) / 2)] + values[Math.floor(count / 2)]) / 2;
  }
  return { pairs, metrics: {
    owned_ns_per_batch: median(p => p.ownedNs) / batches,
    temporary_ns_per_batch: median(p => p.temporaryNs) / batches,
    temporary_to_owned_ratio: median(p => p.temporaryNs / p.ownedNs),
  } };
}

function run() {
  const { values } = parseArgs({ options: {
    samples: { type: "string", default: "10" }, zig: { type: "string" },
  } });
  const count = sampleCount(values.samples);
  const ext = process.platform === "win32" ? ".exe" : "";
  const zig = values.zig || process.env.ZIG_BINARY || process.env.ZIG || join(root, "vendors/zig/zig" + ext);
  const version = execFileSync(zig, ["version"], { encoding: "utf8" }).trim();
  const source = join(dir, "bench.zig");
  const workloadSha256 = createHash("sha256").update(readFileSync(source)).update(readFileSync(import.meta.filename)).digest("hex");
  const work = mkdtempSync(join(tmpdir(), "electrobun-bindings-"));
  try {
    const samples = {}, metrics = {};
    for (const mode of ["ReleaseSmall", "ReleaseFast"]) {
      const exe = join(work, mode + ext);
      const optimize = "-O" + mode;
      execFileSync(zig, ["build-exe", optimize, "-lc", "--dep", "guest_string", "--dep", "reactive",
        "-Mroot=" + source, optimize, "-Mguest_string=" + join(root, "src/hop/native/guest_string.zig"),
        optimize, "-Mreactive=" + join(root, "src/ui-core/src/reactive.zig"),
        "-femit-bin=" + exe, "--cache-dir", join(work, "cache"),
      ], { stdio: ["ignore", "inherit", "inherit"], timeout: 600000, windowsHide: true });
      const output = execFileSync(exe, [String(count)], { encoding: "utf8", timeout: 600000, windowsHide: true });
      const result = summarize(output, count);
      samples[mode] = result.pairs;
      for (const [key, value] of Object.entries(result.metrics)) metrics[mode + "_" + key] = value;
    }
    console.log(JSON.stringify({ suite: "bindings", schemaVersion: 1, zig: version, workloadSha256,
      sampleCount: count, batchesPerSample: batches, updatesPerBatch: 10, warmupBatches: 1024, samples, metrics }));
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) run();
