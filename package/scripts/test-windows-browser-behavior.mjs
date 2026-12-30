import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { copyFileSync, existsSync, lstatSync, mkdirSync, mkdtempSync, realpathSync } from "node:fs";
import { rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { msvcEnvironment } from "./windows-msvc-environment.mjs";
import { windowsBinaryArchitecture } from "./windows-binary-architecture.mjs";

if (process.platform !== "win32") {
  console.log("Windows browser-behavior integration test skipped on this platform.");
} else {
  const packageRoot = resolve(import.meta.dirname, "..");
  assert.ok(process.env.ELECTROBUN_NATIVE_WRAPPER_DLL, "Set ELECTROBUN_NATIVE_WRAPPER_DLL to the newly built wrapper");
  const wrapper = resolve(process.env.ELECTROBUN_NATIVE_WRAPPER_DLL);
  assert.ok(existsSync(wrapper), "Native wrapper must exist");
  const arch = windowsBinaryArchitecture(wrapper);
  const env = msvcEnvironment({ arch });
  const temporaryRoot = realpathSync(tmpdir());
  const directory = mkdtempSync(join(temporaryRoot, "electrobun-browser-behavior-native-"));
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
  function compile(name, source) {
    const executable = join(directory, "bin", name + ".exe");
    run("cl.exe", ["/nologo", "/std:c++20", "/EHsc", "/utf-8", "/MT", "/DNOMINMAX", "/UNDEBUG",
      join(packageRoot, source), `/Fo${join(directory, name + ".obj")}`, `/Fe${executable}`, "user32.lib", "ole32.lib"], env, 180_000);
    return executable;
  }
  try {
    mkdirSync(join(directory, "bin"));
    mkdirSync(join(directory, "Resources"));
    copyFileSync(join(packageRoot, "src/sdks/hop/starter/icon.ico"), join(directory, "Resources/app.ico"));
    const testEnv = { ...env, LOCALAPPDATA: join(directory, "appdata") };
    const dispatcher = compile("dispatcher-startup", "src/native/win/dispatcher_startup_test.cpp");
    // Each process starts without a dispatcher. Bound hangs in both native calls and shutdown.
    for (const mode of ["direct", "worker"]) {
      const log = run(dispatcher, [wrapper, mode], testEnv, 20_000);
      assert.ok(log.includes(`PASS: ${mode} dispatcher startup`), log);
      console.log(log);
    }
    const executable = compile("browser-behavior-regression", "src/native/shared/windows_browser_behavior_test.cpp");
    const output = run(executable, [wrapper], testEnv, 120_000);
    assert.match(output, /PASS: Ctrl-held host navigation and real WebView2 popup routing/);
    assert.match(output, /PASS: real hiddenInset maximization respects monitor work area/);
    assert.match(output, /PASS: packaged window icon sizes/);
    assert.match(output, /PASS: native overlay caption remains accessible/);
    console.log(output);
  } finally {
    const target = resolve(directory);
    assert.equal(dirname(target).toLowerCase(), temporaryRoot.toLowerCase());
    assert.ok(basename(target).startsWith("electrobun-browser-behavior-native-"));
    assert.ok(!lstatSync(target).isSymbolicLink());
    assert.equal(realpathSync(target).toLowerCase(), target.toLowerCase());
    await rm(target, { recursive: true, force: true, maxRetries: 20, retryDelay: 200 });
  }
}
