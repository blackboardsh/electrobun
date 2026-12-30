import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, lstatSync, mkdtempSync, realpathSync } from "node:fs";
import { rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { msvcEnvironment } from "./windows-msvc-environment.mjs";
import { windowsBinaryArchitecture } from "./windows-binary-architecture.mjs";

if (process.platform !== "win32") {
  console.log("Windows session integration test skipped on this platform.");
} else {
  const packageRoot = resolve(import.meta.dirname, "..");
  assert.ok(process.env.ELECTROBUN_NATIVE_WRAPPER_DLL, "Set ELECTROBUN_NATIVE_WRAPPER_DLL to the newly built wrapper");
  const wrapper = resolve(process.env.ELECTROBUN_NATIVE_WRAPPER_DLL);
  assert.ok(existsSync(wrapper), "Native wrapper must exist");
  const arch = windowsBinaryArchitecture(wrapper);
  const env = msvcEnvironment({ arch });
  const temporaryRoot = realpathSync(tmpdir());
  const directory = mkdtempSync(join(temporaryRoot, "electrobun-session-native-"));
  const executable = join(directory, "session-regression.exe");
  function run(command, args, environment, timeout) {
    // Bun's Windows spawnSync can retain its working-directory handle. Keep
    // that handle out of the disposable fixture so cleanup can remove it.
    const result = spawnSync(command, args, { cwd: packageRoot, env: environment, windowsHide: true,
      encoding: "utf8", timeout, maxBuffer: 4 * 1024 * 1024 });
    assert.ifError(result.error);
    if (result.status !== 0) console.error(`Native test status=${result.status} signal=${result.signal}\n${result.stdout || ""}${result.stderr || ""}`);
    assert.equal(result.status, 0, `${command} failed:\n${result.stdout || ""}${result.stderr || ""}`);
    return `${result.stdout || ""}${result.stderr || ""}`;
  }
  try {
    const helperTest = join(directory, "session-json-regression.exe");
    run("cl.exe", ["/nologo", "/std:c++20", "/EHsc", "/utf-8", "/MT", "/DNOMINMAX", "/UNDEBUG",
      `/I${join(packageRoot, "vendors/webview2/Microsoft.Web.WebView2/build/native/include")}`,
      join(packageRoot, "src/native/shared/webview2_session_test.cpp"),
      `/Fo${join(directory, "session-json-regression.obj")}`, `/Fe${helperTest}`, "ole32.lib", "windowsapp.lib"], env, 180_000);
    console.log(run(helperTest, [], env, 20_000));
    run("cl.exe", ["/nologo", "/std:c++20", "/EHsc", "/utf-8", "/MT", "/DNOMINMAX", "/UNDEBUG",
      join(packageRoot, "src/native/shared/windows_session_integration_test.cpp"),
      `/Fo${join(directory, "session-regression.obj")}`, `/Fe${executable}`, "user32.lib", "ole32.lib"], env, 180_000);
    const output = run(executable, [wrapper], { ...env, LOCALAPPDATA: join(directory, "appdata") }, 120_000);
    assert.match(output, /PASS: real WebView2 live\/offline partition isolation/);
    assert.match(output, /PASS: WebView2 rejects native popups on network-configured partitions/);
    assert.match(output, /PASS: real hidden WGPU child remains hidden/);
    assert.match(output, /PASS: WGPU reattachment isolates input and preserves the replacement frame/);
    console.log(output);

    // Stage the fake only after the normal WebView2 and UI tests have exited.
    // The second process resolves the DLL beside the disposable executable.
    const fixture = join(directory, "webgpu_dawn.dll");
    run("cl.exe", ["/nologo", "/std:c++20", "/EHsc", "/utf-8", "/MT", "/LD", "/DNOMINMAX", "/UNDEBUG",
      `/I${join(packageRoot, "vendors", "wgpu", `win-${arch}`, "include")}`,
      join(packageRoot, "src/native/shared/windows_cube_test.cpp"),
      `/Fo${join(directory, "windows_cube_test.obj")}`, `/Fe${fixture}`, "user32.lib",
      "/link", `/IMPLIB:${join(directory, "webgpu_dawn.lib")}`], env, 180_000);
    const cube = run(executable, [wrapper, fixture], { ...env, LOCALAPPDATA: join(directory, "cube-appdata") }, 45_000);
    assert.match(cube, /PASS: Windows cube timers, late completions, view replacement and shutdown/);
    console.log(cube);
  } finally {
    const target = resolve(directory);
    assert.equal(dirname(target).toLowerCase(), temporaryRoot.toLowerCase());
    assert.ok(basename(target).startsWith("electrobun-session-native-"));
    assert.ok(!lstatSync(target).isSymbolicLink());
    assert.equal(realpathSync(target).toLowerCase(), target.toLowerCase());
    await rm(target, { recursive: true, force: true, maxRetries: 20, retryDelay: 200 });
  }
}
