import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { execFileSync, spawn } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { selectHutchBinary } from "./hutch-launcher.mjs";

// This is an explicit desktop integration task: it moves the real pointer and
// needs an exclusive GUI slot plus existing event-injection permission. It never
// requests TCC permission or changes the user's double-click preference.
if (process.platform !== "darwin") {
  console.log("SKIP: macOS OS-input integration requires AppKit");
  process.exit(0);
}
const packageDir = resolve(fileURLToPath(new URL("..", import.meta.url)));
const sourceFixture = join(packageDir, "test-apps/macos-window-input");
const runtime = process.argv.find((arg) => arg.startsWith("--runtime="))?.slice(10) ?? "bun";
assert(["bun", "cottontail"].includes(runtime), "runtime must be bun or cottontail");
const temporary = mkdtempSync(join(tmpdir(), "electrobun-os-input-"));
const injector = join(temporary, "injector");
const observerPath = join(temporary, "geometry-observer.dylib");
const fixture = join(temporary, "fixture");
const delay = (ms) => new Promise((done) => setTimeout(done, ms));
const sha256 = (path) => createHash("sha256").update(readFileSync(path)).digest("hex");
let app;
let origin;
let pointer;
let log = "";
const report = { runtime, os: execFileSync("sw_vers", ["-productVersion"], { encoding: "utf8" }).trim(),
  checks: [], commandReceipts: [], commandReceiptLimit: 16 };
let commandSequence = 0;
function focusReceipt(state) {
  const nativeState = (native) => native && Object.fromEntries([
    "windowNumber", "windowClass", "key", "main", "visible", "miniaturized",
    "canBecomeKey", "canBecomeMain", "appActive", "appKeyWindowNumber", "appMainWindowNumber",
    "windowFrame", "timestamp", "uptime", "eventCount", "droppedEvents", "error",
  ].filter((key) => key in native).map((key) => [key, native[key]]));
  return { focused: state.focused, peerFocused: state.peerFocused,
    frame: state.frame, peerFrame: state.peerFrame, minimized: state.minimized,
    focusSequence: state.focusSequence,
    native: nativeState(state.native), peerNative: nativeState(state.native?.peer) };
}
try {
  execFileSync("xcrun", ["clang", "-framework", "ApplicationServices",
    join(packageDir, "src/native/macos/window_input_injector.m"), "-o", injector]);
  execFileSync("xcrun", ["clang", "-fobjc-arc", "-fblocks", "-dynamiclib",
    "-framework", "Cocoa", "-framework", "QuartzCore",
    join(packageDir, "src/native/macos/window_geometry_observer.m"), "-o", observerPath]);
  pointer = JSON.parse(execFileSync(injector, ["status"], { encoding: "utf8" }));
  report.pointerBefore = pointer;
  if (!pointer.trusted || !pointer.postEvents) {
    if (process.env.ELECTROBUN_REQUIRE_OS_INPUT === "1") throw new Error("Existing AX/CGPostEvents permission is required");
    console.log("SKIP: existing AX/CGPostEvents permission is unavailable");
    process.exitCode = 0;
  } else {
    const devkit = process.env.HUTCH_ELECTROBUN_DEVKIT_ROOT ?? join(packageDir, "dist");
    const manifestPath = join(devkit, "native-devkit.json");
    assert(existsSync(manifestPath), `Build the local Electrobun devkit first: ${devkit}`);
    const manifest = JSON.parse(readFileSync(manifestPath, "utf8"));
    const version = manifest.product?.version;
    assert.equal(typeof version, "string", "native devkit must identify its product version");
    report.electrobunVersion = version;
    report.devkitManifestSha256 = sha256(manifestPath);
    mkdirSync(join(fixture, "src"), { recursive: true });
    for (const path of ["package.json", "electrobun.config.ts", "src/main.ts"])
      copyFileSync(join(sourceFixture, path), join(fixture, path));
    const pragma = readFileSync(join(packageDir, "hutch.config.ts"), "utf8").split(/\r?\n/, 1)[0];
    assert.match(pragma, /^\/\/ @hutch cli=\S+ cottontail=\S+$/);
    const config = readFileSync(join(sourceFixture, "hutch.config.ts"), "utf8").split(/\r?\n/).slice(1).join("\n");
    writeFileSync(join(fixture, "hutch.config.ts"), pragma + "\n" + config);
    report.hutchPragma = pragma;
    execFileSync(selectHutchBinary(), ["electrobun", "build", "--env=dev"], {
      cwd: fixture, stdio: "inherit", timeout: 120_000,
      env: { ...process.env, HUTCH_ELECTROBUN_DEVKIT_ROOT: devkit,
        ELECTROBUN_WINDOW_INPUT_RUNTIME: runtime, ELECTROBUN_WINDOW_INPUT_SDK_VERSION: version },
    });
    const build = join(fixture, "build", `dev-macos-${process.arch}`);
    const bundle = join(build, readdirSync(build).find((name) => name.endsWith(".app")));
    const macos = join(bundle, "Contents/MacOS");
    report.nativeWrapperSha256 = sha256(join(macos, "libNativeWrapper.dylib"));
    report.coreSha256 = sha256(join(macos, "libElectrobunCore.dylib"));
    report.preloadSha256 = sha256(join(bundle, "Contents/Resources/preload-full.js"));
    report.fixtureSha256 = sha256(join(fixture, "src/main.ts"));
    report.doubleClickAction = pointer.doubleClickAction;
    const readyFile = join(temporary, "ready.json");
    app = spawn(join(macos, "launcher"), [], {
      cwd: macos, detached: true, stdio: ["ignore", "pipe", "pipe"],
      env: { ...process.env, ELECTROBUN_WINDOW_INPUT_READY_FILE: readyFile,
        ELECTROBUN_WINDOW_GEOMETRY_OBSERVER: observerPath,
        ELECTROBUN_WINDOW_INPUT_AUTOMATION_LAYOUT: "1" },
    });
    app.stdout.on("data", (chunk) => { log += chunk; });
    app.stderr.on("data", (chunk) => { log += chunk; });
    async function until(check, label, timeout = 20_000) {
      const deadline = Date.now() + timeout;
      while (Date.now() < deadline) {
        if (app.exitCode !== null) throw new Error(`Fixture exited (${app.exitCode}): ${log.slice(-8000)}`);
        const result = await check();
        if (result) return result;
        await delay(40);
      }
      throw new Error(`Timed out: ${label}\n${log.slice(-8000)}`);
    }
    await until(() => {
      if (!existsSync(readyFile)) return false;
      try { origin = JSON.parse(readFileSync(readyFile, "utf8")).origin; return Boolean(origin); } catch { return false; }
    }, "app startup");
    const status = async (path = "/status") => {
      const receipt = path === "/reset" || path === "/background"
        ? { sequence: ++commandSequence, path, requestedAt: Date.now(), startedMs: performance.now() } : undefined;
      if (receipt) {
        report.commandReceipts.push(receipt);
        if (report.commandReceipts.length > report.commandReceiptLimit) report.commandReceipts.shift();
      }
      try {
        const response = await fetch(origin + path, { signal: AbortSignal.timeout(5000) });
        if (receipt) receipt.status = response.status;
        assert(response.ok);
        const state = await response.json();
        report.lastObserved = state;
        if (receipt) receipt.state = focusReceipt(state);
        return state;
      } catch (error) {
        if (receipt) receipt.error = String(error);
        throw error;
      } finally {
        if (receipt) {
          receipt.completedAt = Date.now();
          receipt.durationMs = performance.now() - receipt.startedMs;
        }
      }
    };
    await until(async () => (await status()).ready, "real WebKit document ready");
    for (const [dx, dy] of [[140, 90], [-80, 60]]) {
      await status("/reset");
      await delay(300);
      const before = await status();
      // DOM readiness alone does not prove that WebKit is still presented at
      // the window's origin. A parked mirror layer cannot receive this input.
      // Do not repair it with a hover, resize, or another activation attempt.
      assert(before.native?.viewPresent, "native input view must exist");
      assert.deepEqual(before.native.layerPosition, { x: 0, y: 0 },
        "the input view's presentation layer must remain at the visible content origin");
      const start = { x: before.frame.x + 200, y: before.frame.y + 45 };
      const samples = [];
      const check = { type: "drag", requestedDelta: { x: dx, y: dy }, before, start, samples };
      report.checks.push(check);
      const input = spawn(injector, ["drag", `${start.x}`, `${start.y}`, `${dx}`, `${dy}`]);
      const exit = new Promise((done, reject) => {
        input.once("error", reject);
        input.once("exit", (code) => code === 0 ? done() : reject(new Error(`Injector exited ${code}`)));
      });
      while (input.exitCode === null) {
        samples.push((await status()).frame);
        await delay(35);
      }
      await exit;
      const moved = await until(async () => {
        const state = await status();
        return Math.abs(state.frame.x - before.frame.x - dx) <= 3 &&
          Math.abs(state.frame.y - before.frame.y - dy) <= 3 ? state : false;
      }, "CSS drag window follows the physical pointer", 5000);
      const points = samples.filter((frame, index) => !index ||
        frame.x !== samples[index - 1].x || frame.y !== samples[index - 1].y);
      assert(points.length >= 5, "must observe intermediate native window movement");
      for (let i = 1; i < points.length; i++) {
        assert((points[i].x - points[i - 1].x) * Math.sign(dx) >= -2, "drag must not jitter backwards horizontally");
        assert((points[i].y - points[i - 1].y) * Math.sign(dy) >= -2, "drag must not jitter backwards vertically");
      }
      execFileSync(injector, ["move", `${start.x + dx + 100}`, `${start.y + dy + 100}`]);
      await delay(350);
      const released = await status();
      assert.deepEqual(released.frame, moved.frame, "window must stop following after physical mouse release");
      Object.assign(check, {
        actualDelta: { x: moved.frame.x - before.frame.x, y: moved.frame.y - before.frame.y },
        intermediateFrames: points, releaseStopped: true });
    }
    await status("/reset");
    await status("/background");
    await until(async () => !(await status()).focused, "peer window activation");
    const inactive = await status();
    execFileSync(injector, ["click", `${inactive.frame.x + 140}`, `${inactive.frame.y + 150}`]);
    const clicked = await until(async () => {
      const state = await status();
      return state.events.some((event) => event.type === "button-click") ? state : false;
    }, "first inactive-window physical click reaches the page");
    assert.equal(clicked.events.filter((event) => event.type === "button-click").length, 1);
    assert.deepEqual(clicked.frame, inactive.frame, "a button click must not drag the window");
    report.checks.push({ type: "inactive-first-click", clicks: 1, events: clicked.events });
    await status("/reset");
    await delay(300);
    const initial = await status();
    execFileSync(injector, ["double", `${initial.frame.x + 200}`, `${initial.frame.y + 45}`]);
    const action = pointer.doubleClickAction;
    let doubleClicked;
    if (["Maximize", "Zoom", "Fill"].includes(action)) {
      doubleClicked = await until(async () => {
        const state = await status();
        return Math.abs(state.frame.width - initial.frame.width) > 100 ? state : false;
      }, "physical double-click follows the native resize preference");
    } else if (action === "Minimize") {
      doubleClicked = await until(async () => { const state = await status(); return state.minimized ? state : false; }, "native minimize preference");
    } else {
      await delay(500);
      doubleClicked = await status();
      assert.deepEqual(doubleClicked.frame, initial.frame);
    }
    report.checks.push({ type: "double-click", action, before: initial.frame, after: doubleClicked.frame });
    report.passed = true;
  }
} catch (error) {
  report.passed = false;
  report.error = error.stack ?? String(error);
  console.error(report.error);
  process.exitCode = 1;
} finally {
  if (origin) { try { await fetch(origin + "/quit"); } catch {} }
  if (app && app.exitCode === null) {
    for (let i = 0; i < 50 && app.exitCode === null; ++i) await delay(100);
    if (app.exitCode === null) { try { process.kill(-app.pid, "SIGTERM"); } catch {} }
  }
  if (pointer?.postEvents) {
    try { execFileSync(injector, ["move", `${pointer.x}`, `${pointer.y}`]); } catch {}
  }
  if (process.env.ELECTROBUN_WINDOW_INPUT_REPORT) {
    writeFileSync(process.env.ELECTROBUN_WINDOW_INPUT_REPORT, JSON.stringify({ ...report, log }, null, 2));
  }
  console.log(JSON.stringify(report, null, 2));
  rmSync(temporary, { recursive: true, force: true });
}
