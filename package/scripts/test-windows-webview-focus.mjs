import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, lstatSync, mkdtempSync, realpathSync } from "node:fs";
import { rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { msvcEnvironment } from "./windows-msvc-environment.mjs";
import { windowsBinaryArchitecture } from "./windows-binary-architecture.mjs";

const localOnly = process.argv[2] === "--local-siblings";
const activateFixture = process.argv[2] === "--activate-fixture";
assert.ok(process.argv.length === 2 || (process.argv.length === 3 && (localOnly || activateFixture)),
  "Usage: test-windows-webview-focus.mjs [--local-siblings | --activate-fixture]");
if (activateFixture) {
  assert.ok(process.platform === "win32" && process.env.GITHUB_ACTIONS === "true" &&
    process.env.RUNNER_ENVIRONMENT === "github-hosted" && process.env.RUNNER_OS === "Windows" &&
    process.env.RUNNER_ARCH === "ARM64", "Fixture activation requires a disposable GitHub-hosted Windows ARM64 runner");
}

if (process.platform !== "win32") {
  console.log("Windows WebView2 focus integration test skipped on this platform.");
} else {
  const packageRoot = resolve(import.meta.dirname, "..");
  assert.ok(process.env.ELECTROBUN_NATIVE_WRAPPER_DLL, "Set ELECTROBUN_NATIVE_WRAPPER_DLL to the newly built wrapper");
  const wrapper = resolve(process.env.ELECTROBUN_NATIVE_WRAPPER_DLL);
  assert.ok(existsSync(wrapper), "Native wrapper must exist");
  const arch = windowsBinaryArchitecture(wrapper);
  if (activateFixture) assert.equal(arch, "arm64", "Expected native ARM64 fixture");
  const env = msvcEnvironment({ arch });
  const temporaryRoot = realpathSync(tmpdir());
  const directory = mkdtempSync(join(temporaryRoot, "electrobun-webview-focus-native-"));
  const executable = join(directory, "webview-focus-regression.exe");
  function run(command, args, environment, timeout) {
    const result = spawnSync(command, args, { cwd: packageRoot, env: environment, windowsHide: true,
      encoding: "utf8", timeout, maxBuffer: 4 * 1024 * 1024 });
    assert.ifError(result.error);
    assert.equal(result.status, 0, `${command} failed (${result.status}):\n${result.stdout || ""}${result.stderr || ""}`);
    return `${result.stdout || ""}${result.stderr || ""}`;
  }
  try {
    run("cl.exe", ["/nologo", "/std:c++20", "/EHsc", "/utf-8", "/MT", "/DNOMINMAX", "/UNDEBUG",
      join(packageRoot, "src/native/shared/windows_webview_focus_test.cpp"),
      `/Fo${join(directory, "webview-focus-regression.obj")}`, `/Fe${executable}`, "user32.lib", "ole32.lib"], env, 180_000);
    // The default suite requires an interactive desktop and restores the
    // previous foreground. Never fall back silently to the PTY-only suite.
    const args = [wrapper, ...process.argv.slice(2)];
    const output = run(executable, args, { ...env, LOCALAPPDATA: join(directory, "appdata") }, 180_000);
    if (localOnly) {
      assert.match(output, /^PASS: Local WebView2 sibling native focus, blur and retirement/m);
    } else {
      assert.equal((output.match(/^PASS: /gm) || []).length, 7, "All real WebView2 focus scenarios must run");
    }
    console.log(output);
  } finally {
    const target = resolve(directory);
    assert.equal(dirname(target).toLowerCase(), temporaryRoot.toLowerCase());
    assert.ok(basename(target).startsWith("electrobun-webview-focus-native-"));
    assert.ok(!lstatSync(target).isSymbolicLink());
    assert.equal(realpathSync(target).toLowerCase(), target.toLowerCase());
    await rm(target, { recursive: true, force: true, maxRetries: 20, retryDelay: 200 });
  }
}
