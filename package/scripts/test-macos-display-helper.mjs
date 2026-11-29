import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

// Drives only the native helper's existing lifecycle protocol. The complete
// window fixture remains responsible for Electrobun geometry and input checks.
export function runDisplayHelper({ command, args = [], timeoutMs = 20_000, cleanupGraceMs = 15_000 }) {
  return new Promise((resolveRun) => {
    const result = { stdout: "", stderr: "", phases: [], exitCode: null, signal: null,
      timedOut: false, interrupted: null };
    const child = spawn(command, args, { detached: process.platform !== "win32", stdio: ["pipe", "pipe", "pipe"] });
    let buffer = "";
    let cleanupRequested = false;
    let killTimer;
    const cleanup = () => {
      if (cleanupRequested) return;
      cleanupRequested = true;
      if (!child.stdin.destroyed && !child.stdin.writableEnded) child.stdin.end("\n");
      killTimer = setTimeout(() => {
        if (child.exitCode !== null || child.signalCode !== null) return;
        try {
          if (process.platform === "win32") child.kill("SIGKILL");
          else if (child.pid) process.kill(-child.pid, "SIGKILL");
        } catch (error) { if (error.code !== "ESRCH") result.cleanupError = String(error); }
      }, cleanupGraceMs);
    };
    const parse = (line) => {
      if (!line.trim()) return;
      try {
        const phase = JSON.parse(line);
        result.phases.push(phase);
        if (["ready", "unsupported", "error"].includes(phase.phase)) cleanup();
      } catch (error) {
        result.protocolError = `Invalid helper JSON: ${error.message}: ${line.slice(0, 200)}`;
        cleanup();
      }
    };
    child.stdout.on("data", (chunk) => {
      result.stdout += chunk;
      buffer += chunk;
      let newline;
      while ((newline = buffer.indexOf("\n")) !== -1) {
        parse(buffer.slice(0, newline));
        buffer = buffer.slice(newline + 1);
      }
    });
    child.stderr.on("data", (chunk) => { result.stderr += chunk; });
    child.stdin.on("error", (error) => {
      if (error.code !== "EPIPE") result.protocolError = `Helper stdin: ${error.message}`;
    });
    child.on("error", (error) => { result.spawnError = String(error); });
    const interrupt = (signal) => { result.interrupted = signal; cleanup(); };
    process.on("SIGINT", interrupt);
    process.on("SIGTERM", interrupt);
    const timeout = setTimeout(() => { result.timedOut = true; cleanup(); }, timeoutMs);
    child.on("close", (code, signal) => {
      if (buffer.trim()) parse(buffer);
      clearTimeout(timeout);
      clearTimeout(killTimer);
      process.off("SIGINT", interrupt);
      process.off("SIGTERM", interrupt);
      result.exitCode = code;
      result.signal = signal;
      resolveRun(result);
    });
  });
}

function inventory(displays) {
  return displays.map(({ id, main, bounds, mode, backingScale, mirrorOf }) =>
    ({ id, main, bounds, mode, backingScale, mirrorOf })).sort((a, b) => a.id - b.id);
}

async function main() {
  assert.equal(process.platform, "darwin", "The display helper requires native macOS");
  const argument = process.argv.slice(2);
  assert(argument.every((value) => value.startsWith("--output-dir=")), "Only --output-dir=PATH is supported");
  const output = argument[0]?.slice("--output-dir=".length) || mkdtempSync(join(tmpdir(), "electrobun-display-helper-"));
  mkdirSync(output, { recursive: true });
  const packageDir = resolve(fileURLToPath(new URL("..", import.meta.url)));
  const source = join(packageDir, "src/native/macos/window_display_probe.m");
  const executable = join(output, "display-probe");
  const sha256 = (path) => createHash("sha256").update(readFileSync(path)).digest("hex");
  const report = { status: "failed", arch: process.arch, source, sourceSha256: sha256(source), output };
  let compiled = false;
  try {
    const compileArgs = ["clang", "-fobjc-arc", "-fblocks", "-framework", "Cocoa",
      "-framework", "CoreGraphics", source, "-o", executable];
    report.compileArgs = compileArgs;
    const compiler = spawnSync("xcrun", compileArgs, { encoding: "utf8", timeout: 60_000 });
    writeFileSync(join(output, "compile.stdout.log"), compiler.stdout ?? "");
    writeFileSync(join(output, "compile.stderr.log"), compiler.stderr ?? "");
    assert.equal(compiler.status, 0, `Helper compilation failed: ${compiler.error ?? compiler.stderr}`);
    compiled = true;
    report.binarySha256 = sha256(executable);
    const initial = spawnSync(executable, ["--status"], { encoding: "utf8", timeout: 10_000 });
    writeFileSync(join(output, "initial-status.stdout.log"), initial.stdout ?? "");
    writeFileSync(join(output, "initial-status.stderr.log"), initial.stderr ?? "");
    assert.equal(initial.status, 0, `Initial inventory failed: ${initial.error ?? initial.stderr}`);
    report.initial = JSON.parse(initial.stdout);
    report.execution = await runDisplayHelper({ command: executable, args: ["--execute"] });
    writeFileSync(join(output, "helper.stdout.log"), report.execution.stdout);
    writeFileSync(join(output, "helper.stderr.log"), report.execution.stderr);
    const execution = report.execution;
    const before = execution.phases.find(({ phase }) => phase === "before");
    const ready = execution.phases.find(({ phase }) => phase === "ready");
    const cleaned = execution.phases.find(({ phase }) => phase === "cleaned");
    assert(!execution.timedOut && !execution.interrupted, "Helper lifecycle did not complete within its deadline");
    assert(!execution.protocolError && !execution.spawnError, execution.protocolError ?? execution.spawnError);
    assert.equal(execution.exitCode, 0, "Helper lifecycle must exit successfully");
    assert(before && ready && cleaned, "Helper must create a real display and complete cleanup");
    assert.deepEqual(inventory(before.displays), inventory(report.initial.displays), "Helper must start from the observed original inventory");
    assert.equal(cleaned.removed, true, "Temporary displays must be removed");
    assert.equal(cleaned.originalDisplaysRestored, true, "Helper must restore original modes and inventory");
    report.status = "passed";
  } catch (error) {
    report.error = error.stack ?? String(error);
  } finally {
    // An independent process observes WindowServer after helper exit, including
    // every failure path. It must agree exactly with the original inventory.
    if (compiled) {
      const final = spawnSync(executable, ["--status"], { encoding: "utf8", timeout: 10_000 });
      writeFileSync(join(output, "final-status.stdout.log"), final.stdout ?? "");
      writeFileSync(join(output, "final-status.stderr.log"), final.stderr ?? "");
      try {
        assert.equal(final.status, 0, `Final inventory failed: ${final.error ?? final.stderr}`);
        report.final = JSON.parse(final.stdout);
        assert(report.initial, "Initial inventory is required for restoration verification");
        assert.deepEqual(inventory(report.final.displays), inventory(report.initial.displays), "Independent final inventory must exactly match the original");
        report.originalDisplaysRestored = true;
      } catch (error) { report.cleanupError = error.stack ?? String(error); report.status = "failed"; }
    }
    writeFileSync(join(output, "report.json"), JSON.stringify(report, null, 2) + "\n");
    console.log(JSON.stringify(report, null, 2));
    if (report.status !== "passed") process.exitCode = 1;
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch((error) => { console.error(error); process.exitCode = 1; });
}
