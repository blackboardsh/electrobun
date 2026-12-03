#!/usr/bin/env node
// Temporary CI diagnosis: vary one descriptor property in copied fixture code,
// then use the unchanged strict helper runner. Never change the live checkout.
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const variants = ["baseline", "ppi96", "immediate-settings", "full-hd"];
const arguments_ = process.argv.slice(2);
assert(arguments_.every(argument => argument === "--compile-only" ||
  argument.startsWith("--variant=") || argument.startsWith("--output-dir=")),
"Usage: probe-macos-display-descriptors.mjs --variant=baseline|ppi96|immediate-settings|full-hd [--output-dir=PATH] [--compile-only]");
const variant = arguments_.find(argument => argument.startsWith("--variant="))?.slice(10);
assert(variants.includes(variant), `Expected one of: ${variants.join(", ")}`);
assert.equal(process.platform, "darwin", "This probe requires native macOS");
const compileOnly = arguments_.includes("--compile-only");
const output = resolve(arguments_.find(argument => argument.startsWith("--output-dir="))?.slice(13) ||
  mkdtempSync(join(tmpdir(), "electrobun-display-descriptor-")));
const packageDir = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const nativeDir = join(packageDir, "src/native/macos");
const copiedNativeDir = join(output, "fixture/src/native/macos");
const copiedScriptDir = join(output, "fixture/scripts");
mkdirSync(copiedNativeDir, { recursive: true });
mkdirSync(copiedScriptDir, { recursive: true });
const source = readFileSync(join(nativeDir, "window_display_probe.m"), "utf8");
const changes = [];
const replaceExactCount = (text, pattern, replacement, expectedCount, label) => {
  const count = [...text.matchAll(pattern)].length;
  assert.equal(count, expectedCount, `${label}: fixture changed; review the diagnostic patch`);
  changes.push({ label, count });
  return text.replace(pattern, replacement);
};
let modified = source;
if (variant === "ppi96") {
  modified = replaceExactCount(modified, /\/ 220/g, "/ 96", 2, "descriptor PPI 220 to 96");
} else if (variant === "immediate-settings") {
  modified = replaceExactCount(modified, /pump\(0\.15\);/g,
    "/* Diagnostic: apply settings before pumping the run loop. */", 1, "omit pre-settings event pump");
} else if (variant === "full-hd") {
  // Keep every exact logical/pixel geometry assertion aligned with the mode.
  modified = replaceExactCount(modified, /\b1280\b/g, "1920", 5, "requested and asserted width 1920");
  modified = replaceExactCount(modified, /\b800\b/g, "1080", 5, "requested and asserted height 1080");
}
const copiedSource = join(copiedNativeDir, "window_display_probe.m");
const copiedRunner = join(copiedScriptDir, "test-macos-display-helper.mjs");
writeFileSync(copiedSource, modified);
copyFileSync(join(nativeDir, "window_display_readiness.h"), join(copiedNativeDir, "window_display_readiness.h"));
copyFileSync(join(packageDir, "scripts/test-macos-display-helper.mjs"), copiedRunner);
const hash = value => createHash("sha256").update(value).digest("hex");
const provenance = {
  variant, compileOnly, changes,
  originalSourceSha256: hash(source),
  executedSourceSha256: hash(modified),
  strictRunnerSha256: hash(readFileSync(copiedRunner)),
  readinessBudgetSha256: hash(readFileSync(join(copiedNativeDir, "window_display_readiness.h"))),
};
writeFileSync(join(output, "descriptor-variant.json"), JSON.stringify(provenance, null, 2) + "\n");
console.log(JSON.stringify(provenance));

if (compileOnly) {
  // Local validation deliberately does not execute the helper or alter displays.
  const compiled = spawnSync("xcrun", ["clang", "-fobjc-arc", "-fblocks", "-framework", "Cocoa",
    "-framework", "CoreGraphics", copiedSource, "-o", join(output, "display-probe")],
  { encoding: "utf8", timeout: 60_000 });
  writeFileSync(join(output, "compile.stdout.log"), compiled.stdout ?? "");
  writeFileSync(join(output, "compile.stderr.log"), compiled.stderr ?? "");
  assert.equal(compiled.status, 0, `Compilation failed: ${compiled.error ?? compiled.stderr}`);
  console.log(`Compiled ${variant}; no display operations executed.`);
} else {
  // Preserve the original runner's deadlines, assertions, and cleanup protocol.
  const child = spawn(process.execPath, [copiedRunner, `--output-dir=${output}`], { stdio: "inherit" });
  const interrupt = signal => { if (child.exitCode === null) child.kill(signal); };
  const onSigint = () => interrupt("SIGINT");
  const onSigterm = () => interrupt("SIGTERM");
  process.on("SIGINT", onSigint);
  process.on("SIGTERM", onSigterm);
  try {
    const result = await new Promise((done, reject) => {
      child.once("error", reject);
      child.once("exit", (code, signal) => done({ code, signal }));
    });
    process.exitCode = result.code ?? (result.signal === "SIGINT" ? 130 : result.signal === "SIGTERM" ? 143 : 1);
  } finally {
    process.off("SIGINT", onSigint);
    process.off("SIGTERM", onSigterm);
  }
}
