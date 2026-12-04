import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import test from "node:test";
import {
  findNativeSdkEntry, nativeSdkEnvironment, runNativeSdkCommand, verifyNativeSdkReleaseCore,
} from "./test-native-sdk-architecture.mjs";

function fixture(t) {
  const root = mkdtempSync(join(tmpdir(), "native-sdk-harness-test-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  return root;
}

test("selected native child receives only the exact selector, never inherited full or focused modes", async (t) => {
  const root = fixture(t);
  const env = nativeSdkEnvironment({ ...process.env, AUTO_RUN: "1", auto_run_category: "RPC",
    AUTO_RUN_TEST_NAME: "stale test", AUTO_RUN_WGPU: "1", ELECTROBUN_KITCHEN_COVERAGE: "architecture" }, root, "Window setFrame (Zig)");
  const result = await runNativeSdkCommand(process.execPath, ["-e", String.raw`
    const selected = Object.fromEntries(Object.entries(process.env).filter(([key]) => /^(AUTO_RUN|ELECTROBUN_KITCHEN_COVERAGE)/i.test(key)));
    process.stdout.write(JSON.stringify({selected, devkit:process.env.HUTCH_ELECTROBUN_DEVKIT_ROOT, runtime:process.env.HUTCH_RUNTIME}));
  `], { cwd: root, env, log: join(root, "env.log"), timeoutMs: 5_000 });
  assert.equal(result.exitCode, 0);
  assert.deepEqual(JSON.parse(result.output), { selected: { AUTO_RUN_TEST_NAME: "Window setFrame (Zig)" }, devkit: resolve(root), runtime: "bun" });
  assert.ok(!Object.hasOwn(nativeSdkEnvironment(env, root), "AUTO_RUN_TEST_NAME"));
});

test("packaged native entry discovery ignores compiler intermediates and rejects missing or duplicate apps", (t) => {
  const root = fixture(t);
  for (const [platform, folder, name] of [["darwin", "Example.app/Contents/MacOS", "main"], ["linux", "Example/bin", "main"], ["win32", "Example/bin", "main.exe"]]) {
    const variant = join(root, platform);
    mkdirSync(join(variant, ".compiler-cache"), { recursive: true });
    writeFileSync(join(variant, ".compiler-cache", name), "intermediate");
    assert.throws(() => findNativeSdkEntry(variant, platform), /found 0/);
    const app = join(variant, folder);
    mkdirSync(app, { recursive: true });
    writeFileSync(join(app, name), "packaged");
    assert.equal(findNativeSdkEntry(variant, platform), join(app, name));
    mkdirSync(join(variant, "duplicate", folder), { recursive: true });
    writeFileSync(join(variant, "duplicate", folder, name), "duplicate");
    assert.throws(() => findNativeSdkEntry(variant, platform), /found 2/);
  }
});

test("release Core provenance rejects a missing or different bundled library", (t) => {
  const root = fixture(t);
  const devkit = join(root, "release");
  const app = join(root, "app", "bin");
  mkdirSync(devkit);
  mkdirSync(app, { recursive: true });
  const manifest = { layout: { runtime: { coreLibrary: "ElectrobunCore.dll" } } };
  writeFileSync(join(devkit, "ElectrobunCore.dll"), "release-specific Core bytes");
  const entry = join(app, "main.exe");
  assert.throws(() => verifyNativeSdkReleaseCore(entry, devkit, manifest), /missing its release Core/);
  writeFileSync(join(app, "ElectrobunCore.dll"), "published fallback bytes");
  assert.throws(() => verifyNativeSdkReleaseCore(entry, devkit, manifest), /did not bundle/);
  writeFileSync(join(app, "ElectrobunCore.dll"), readFileSync(join(devkit, "ElectrobunCore.dll")));
  assert.match(verifyNativeSdkReleaseCore(entry, devkit, manifest).sha256, /^[a-f0-9]{64}$/);
});

test("command runner retains output and the actual nonzero process status", async (t) => {
  const root = fixture(t);
  const log = join(root, "failure.log");
  const result = await runNativeSdkCommand(process.execPath, ["-e", "process.stdout.write('before failure'); process.stderr.write('native failure'); process.exitCode=37"],
    { cwd: root, env: process.env, log, timeoutMs: 5_000 });
  assert.equal(result.exitCode, 37);
  assert.equal(result.signal, null);
  assert.match(result.output, /before failure/);
  assert.match(result.output, /native failure/);
  assert.equal(readFileSync(log, "utf8"), result.output);
});

test("command watchdog terminates an ordinary subprocess tree and retains failure evidence", async (t) => {
  const root = fixture(t);
  const pidFile = join(root, "child.pid");
  const log = join(root, "timeout.log");
  await assert.rejects(runNativeSdkCommand(process.execPath, ["-e", String.raw`
    const {spawn} = require('node:child_process');
    const child = spawn(process.execPath, ['-e', 'setInterval(()=>{},1000)'], {stdio:'ignore'});
    require('node:fs').writeFileSync(process.argv[1], String(child.pid));
    console.log('child started');
    setInterval(()=>{},1000);
  `, pidFile], { cwd: root, env: process.env, log, timeoutMs: 1_000 }), /timed out/);
  assert.match(readFileSync(log, "utf8"), /child started/);
  const pid = Number(readFileSync(pidFile, "utf8"));
  // Reaping a killed descendant can trail the parent's close event briefly.
  let alive = true;
  for (let attempt = 0; attempt < 50; attempt++) {
    try { process.kill(pid, 0); } catch (error) { assert.equal(error.code, "ESRCH"); alive = false; break; }
    await new Promise((resolveWait) => setTimeout(resolveWait, 20));
  }
  assert.equal(alive, false, `Timed-out native child ${pid} survived cleanup`);
});
