import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, linkSync, lstatSync, mkdirSync, mkdtempSync, readdirSync, realpathSync, symlinkSync, unlinkSync } from "node:fs";
import { rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { msvcEnvironment } from "./windows-msvc-environment.mjs";
import { windowsBinaryArchitecture } from "./windows-binary-architecture.mjs";

if (process.platform !== "win32") {
  console.log("Windows CEF lifecycle integration test skipped on this platform.");
} else {
  const packageRoot = resolve(import.meta.dirname, "..");
  for (const variable of ["ELECTROBUN_NATIVE_WRAPPER_DLL", "ELECTROBUN_CEF_DIR", "ELECTROBUN_CEF_HELPER"]) {
    assert.ok(process.env[variable], `Set ${variable} to an existing local artifact`);
  }
  const wrapper = resolve(process.env.ELECTROBUN_NATIVE_WRAPPER_DLL);
  const cef = realpathSync(resolve(process.env.ELECTROBUN_CEF_DIR));
  const helper = resolve(process.env.ELECTROBUN_CEF_HELPER);
  assert.ok(existsSync(wrapper) && existsSync(helper) && existsSync(join(cef, "libcef.dll")));
  const arch = windowsBinaryArchitecture(wrapper);
  assert.equal(windowsBinaryArchitecture(helper), arch, "CEF helper must match wrapper architecture");
  assert.equal(windowsBinaryArchitecture(join(cef, "libcef.dll")), arch, "CEF DLL must match wrapper architecture");
  const env = msvcEnvironment({ arch });
  const temporaryRoot = realpathSync(tmpdir());
  const directory = mkdtempSync(join(temporaryRoot, "electrobun-cef-lifecycle-"));
  const executable = join(directory, "cef-lifecycle-regression.exe");
  const cefResources = join(directory, "cef");
  const cachedLocales = realpathSync(join(cef, "Resources", "locales"));
  const localesJunction = join(cefResources, "Resources", "locales");
  function run(command, args, environment, timeout) {
    const result = spawnSync(command, args, { cwd: packageRoot, env: environment, windowsHide: true,
      encoding: "utf8", timeout, maxBuffer: 4 * 1024 * 1024 });
    assert.ifError(result.error);
    if (result.status !== 0) console.error(`Native test status=${result.status} signal=${result.signal}\n${result.stdout || ""}${result.stderr || ""}`);
    assert.equal(result.status, 0, `${command} failed:\n${result.stdout || ""}${result.stderr || ""}`);
    return `${result.stdout || ""}${result.stderr || ""}`;
  }
  try {
    // Reuse hundreds of MB of cached CEF assets without copying or downloading.
    mkdirSync(join(cefResources, "Resources"), { recursive: true });
    for (const entry of readdirSync(cef, { withFileTypes: true })) {
      if (!entry.isFile()) continue;
      if (/\.(dll|dat|bin|json)$/.test(entry.name)) linkSync(join(cef, entry.name), join(directory, entry.name));
      else if (entry.name.endsWith(".pak")) {
        linkSync(join(cef, entry.name), join(cefResources, entry.name));
        // Chromium loads some built-in UI resources from the executable path
        // before applying resources_dir_path, including scaled image packs.
        linkSync(join(cef, entry.name), join(directory, entry.name));
      }
    }
    linkSync(helper, join(directory, "cef-lifecycle-regression Helper.exe"));
    symlinkSync(cachedLocales, localesJunction, "junction");
    run("cl.exe", ["/nologo", "/std:c++20", "/EHsc", "/utf-8", "/MT", "/DNOMINMAX", "/UNDEBUG",
      join(packageRoot, "src/native/shared/windows_cef_lifecycle_test.cpp"),
      `/Fo${join(directory, "cef-lifecycle-regression.obj")}`, `/Fe${executable}`, "user32.lib", "gdi32.lib", "ole32.lib"], env, 180_000);
    const output = run(executable, [wrapper], { ...env, LOCALAPPDATA: join(directory, "appdata") }, 120_000);
    assert.match(output, /PASS: real CEF windowed, offscreen, and pending removal drain/);
    assert.match(output, /PASS: real hidden CEF child stays hidden/);
    assert.match(output, /PASS: delayed real CEF creation preserves queued geometry, masks, and logical sibling order/);
    assert.match(output, /PASS: real OSR creation and resize preserve the owner region and non-client frame/);
    assert.match(output, /CefShutdown complete/);
    assert.doesNotMatch(output, /Timed out waiting/);
    assert.doesNotMatch(output, /Failed to load .*\.pak|Failed to parse extension manifest|Unable to load bitmap/);
    console.log(output);
  } finally {
    const target = resolve(directory);
    assert.equal(dirname(target).toLowerCase(), temporaryRoot.toLowerCase());
    assert.ok(basename(target).startsWith("electrobun-cef-lifecycle-"));
    assert.ok(!lstatSync(target).isSymbolicLink());
    assert.equal(realpathSync(target).toLowerCase(), target.toLowerCase());
    // Remove only the junction itself before recursively deleting our fixture.
    if (existsSync(localesJunction)) {
      assert.ok(lstatSync(localesJunction).isSymbolicLink());
      assert.equal(realpathSync(localesJunction).toLowerCase(), cachedLocales.toLowerCase());
      unlinkSync(localesJunction);
    }
    await rm(target, { recursive: true, force: true, maxRetries: 20, retryDelay: 200 });
  }
}
