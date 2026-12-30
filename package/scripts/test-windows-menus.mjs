import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, lstatSync, mkdtempSync, realpathSync } from "node:fs";
import { rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { msvcEnvironment } from "./windows-msvc-environment.mjs";
import { windowsBinaryArchitecture } from "./windows-binary-architecture.mjs";

if (process.platform !== "win32") {
  console.log("Windows menu integration test skipped on this platform.");
} else {
  const packageRoot = resolve(import.meta.dirname, "..");
  assert.ok(process.env.ELECTROBUN_NATIVE_WRAPPER_DLL, "Set ELECTROBUN_NATIVE_WRAPPER_DLL to the newly built wrapper");
  const wrapper = resolve(process.env.ELECTROBUN_NATIVE_WRAPPER_DLL);
  assert.ok(existsSync(wrapper), "Native wrapper must exist");
  const env = msvcEnvironment({ arch: windowsBinaryArchitecture(wrapper) });
  const temporaryRoot = realpathSync(tmpdir());
  const directory = mkdtempSync(join(temporaryRoot, "electrobun-menu-native-"));
  const executable = join(directory, "menu-regression.exe");
  function run(command, args, environment, timeout) {
    const result = spawnSync(command, args, { cwd: packageRoot, env: environment,
      // SW_HIDE in STARTUPINFO overrides the fixture's first ShowWindow.
      // The context menu must own the foreground before testing native input.
      windowsHide: command !== executable, encoding: "utf8", timeout, maxBuffer: 4 * 1024 * 1024 });
    assert.ifError(result.error);
    assert.equal(result.status, 0, `${command} failed:\n${result.stdout || ""}${result.stderr || ""}`);
    return `${result.stdout || ""}${result.stderr || ""}`;
  }
  try {
    run("cl.exe", ["/nologo", "/std:c++20", "/EHsc", "/utf-8", "/MT", "/DNOMINMAX", "/UNDEBUG",
      join(packageRoot, "src/native/shared/windows_menu_integration_test.cpp"),
      `/Fo${join(directory, "menu-regression.obj")}`, `/Fe${executable}`, "user32.lib"], env, 180_000);
    const output = run(executable, [wrapper], { ...env, LOCALAPPDATA: join(directory, "appdata") }, 120_000);
    assert.match(output, /PASS: Windows context popup first, nested and cancel/);
    assert.match(output, /PASS: Windows tray popup first, nested and cancel/);
    assert.match(output, /PASS: 65,600 native command allocations retain 16-bit routing and bounded handles/);
    assert.match(output, /PASS: retained menu generation routes its original action during replacement/);
    assert.match(output, /PASS: accelerator-style callbacks repeat and shared menu survives one window closing/);
    console.log(output);
  } finally {
    const target = resolve(directory);
    assert.equal(dirname(target).toLowerCase(), temporaryRoot.toLowerCase());
    assert.ok(basename(target).startsWith("electrobun-menu-native-"));
    assert.ok(!lstatSync(target).isSymbolicLink());
    assert.equal(realpathSync(target).toLowerCase(), target.toLowerCase());
    await rm(target, { recursive: true, force: true, maxRetries: 20, retryDelay: 200 });
  }
}
