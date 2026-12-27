import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { summarize } from "./summary.mjs";

const root = fileURLToPath(new URL("../../../", import.meta.url));
const { values } = parseArgs({
  options: { zig: { type: "string" }, samples: { type: "string", default: "60" } },
});
const count = Number(values.samples);
assert(Number.isInteger(count) && count > 0 && count <= 1000, "--samples must be an integer from 1 to 1000");
const windows = process.platform === "win32";
const zig = values.zig || process.env.ZIG_BINARY || process.env.ZIG ||
  join(root, "vendors", "zig", windows ? "zig.exe" : "zig");
const version = execFileSync(zig, ["version"], { encoding: "utf8" }).trim();
const work = mkdtempSync(join(tmpdir(), "electrobun-perf-ui-"));
try {
  const exe = join(work, windows ? "ui.exe" : "ui");
  const frameworks = process.platform === "darwin"
    ? ["CoreText", "CoreGraphics", "CoreFoundation", "ImageIO"].flatMap(name => ["-framework", name])
    : [];
  execFileSync(zig, [
    "build-exe", "-OReleaseFast", "-lc", ...frameworks, "--dep", "electrobun_ui",
    "-Mroot=" + resolve(root, "scripts/perf/ui/bench.zig"),
    "-OReleaseFast", "-Melectrobun_ui=" + resolve(root, "src/ui-core/src/root.zig"),
    "-femit-bin=" + exe, "--cache-dir", join(work, "cache"),
  ], { stdio: ["ignore", "inherit", "inherit"], timeout: 600000 });
  const data = execFileSync(exe, [String(count)], { timeout: 600000, encoding: "utf8", maxBuffer: 4 << 20 });
  const portable = process.platform !== "darwin" || Boolean(process.env.ELECTROBUN_UI_PORTABLE_TEXT?.match(/^[^0]/));
  console.log(JSON.stringify({
    suite: "ui", schemaVersion: 1, zig: version, platform: process.platform, arch: process.arch,
    textBackend: portable ? "portable" : "coretext", sampleCount: count,
    ...summarize(data, count),
  }));
} finally {
  rmSync(work, { force: true, recursive: true });
}
