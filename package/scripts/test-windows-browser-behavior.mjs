import assert from "node:assert/strict";
import { createServer } from "node:http";
import { spawn, spawnSync } from "node:child_process";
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
    const requests = [];
    const server = createServer((req, res) => {
      requests.push(req.url);
      res.setHeader("Cache-Control", "no-store");
      if (req.url === "/redirect") res.writeHead(302, { Location: "/blocked-redirect" });
      else res.setHeader("Content-Type", "text/html");
      res.end(req.url === "/home"
        ? '<script>window.originalDocument=true;fetch("/subresource")</script><iframe src="/frame"></iframe>'
        : "fixture");
    });
    await new Promise((resolve, reject) => server.once("error", reject).listen(0, "127.0.0.1", resolve));
    let output = "";
    try {
      const origin = `http://127.0.0.1:${server.address().port}`;
      const status = await new Promise((resolve, reject) => {
        const child = spawn(executable, [wrapper, origin], {
          cwd: packageRoot, env: testEnv, windowsHide: true, timeout: 120_000,
        });
        for (const stream of [child.stdout, child.stderr]) stream.on("data", chunk => { output += chunk; });
        child.once("error", reject);
        child.once("close", resolve);
      });
      assert.equal(status, 0, `${output}\nRequests: ${JSON.stringify(requests)}`);
      for (const path of ["/home", "/subresource", "/frame", "/redirect", "/survived", "/after-guard"])
        assert.ok(requests.includes(path), `Missing ${path}: ${JSON.stringify(requests)}`);
      for (const path of ["/initial-denied", "/blocked", "/blocked-redirect", "/credentials", "/guarded", "/done"])
        assert.ok(!requests.includes(path), `Denied request ${path} reached the server: ${JSON.stringify(requests)}`);
      console.log("PASS: WebView2 server received only authorized document requests", requests);
    } finally {
      server.closeAllConnections();
      await new Promise(resolve => server.close(resolve));
    }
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
