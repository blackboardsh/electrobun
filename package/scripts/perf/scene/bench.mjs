import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { summarize } from "./summary.mjs";

const dir = fileURLToPath(new URL("./", import.meta.url));
const { values } = parseArgs({ options: {
  zig: { type: "string" }, samples: { type: "string", default: "12" }, "scene-source": { type: "string" },
} });
const count = Number(values.samples);
assert(Number.isInteger(count) && count > 0 && count <= 1000, "--samples must be an integer from 1 to 1000");
const windows = process.platform === "win32";
const compiler = values.zig || process.env.ZIG_BINARY || process.env.ZIG ||
  resolve(dir, "../../../vendors/zig", windows ? "zig.exe" : "zig");
const version = execFileSync(compiler, ["version"], { encoding: "utf8" }).trim();
const checkout = resolve(values["scene-source"] || resolve(dir, "../../../.."));
const native = join(checkout, "package/src/hop/native");
const sourceRevision = execFileSync("git", ["rev-parse", "HEAD"], { cwd: checkout, encoding: "utf8" }).trim();
const digest = files => {
  const hash = createHash("sha256");
  for (const file of files) hash.update(readFileSync(file)).update("\0");
  return hash.digest("hex");
};
const source = join(dir, "scene.cpp");
const headers = ["pass_presenter.h", "scene_input.h", "scene_slot.h", "software.h", "indexed.h"];
const sourceSha256 = digest(headers.map(file => join(native, file)));
const work = mkdtempSync(join(tmpdir(), "electrobun-perf-scene-"));
try {
  const exe = join(work, windows ? "scene.exe" : "scene");
  execFileSync(compiler, [
    "c++", "-std=c++17", "-Os", "-fno-exceptions", "-fno-rtti", "-fno-threadsafe-statics",
    "-nostdinc++", "-nostdlib++", "-I", native, source, "-o", exe,
  ], { stdio: ["ignore", "inherit", "inherit"], timeout: 300000, windowsHide: true });
  const rows = execFileSync(exe, [String(count)], {
    encoding: "utf8", timeout: 300000, maxBuffer: 4 << 20, windowsHide: true,
  });
  console.log(JSON.stringify({
    suite: "scene", schemaVersion: 1, zig: version, sampleCount: count, warmups: 4,
    platform: process.platform, arch: process.arch, textBackend: "bitmap-digits",
    sourceRevision, sourceSha256, workloadSha256: digest([source, join(dir, "summary.mjs")]),
    timing: "CPU wall time between mapped scene input and presentation sink",
    readback: "simulated mapped RGBA input only", gpuExecution: null, presentation: null,
    ...summarize(rows, count),
  }));
} finally {
  rmSync(work, { recursive: true, force: true });
}
