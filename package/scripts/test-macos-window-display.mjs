import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { execFileSync, spawn } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { selectHutchBinary } from "./hutch-launcher.mjs";

// Requires an exclusive desktop slot. The helper creates a real temporary
// display; neither this test nor its observer fabricates AppKit notifications.
if (process.platform !== "darwin") {
  console.log("SKIP: macOS display transitions require AppKit");
  process.exit(0);
}
const packageDir = resolve(fileURLToPath(new URL("..", import.meta.url)));
const devkit = resolve(process.env.HUTCH_ELECTROBUN_DEVKIT_ROOT ?? join(packageDir, "dist"));
const temporary = mkdtempSync(join(tmpdir(), "electrobun-window-display-"));
const helperPath = join(temporary, "display-probe");
const observerPath = join(temporary, "geometry-observer.dylib");
const requestedRuntime = process.argv.find((arg) => arg.startsWith("--runtime="))?.slice(10);
const runtimes = requestedRuntime ? [requestedRuntime] : ["bun", "cottontail"];
assert(runtimes.every((runtime) => ["bun", "cottontail"].includes(runtime)));
const placementDelay = process.argv.find((arg) => arg.startsWith("--placement-delay-ms="));
if (placementDelay) assert.match(placementDelay, /^--placement-delay-ms=(?:[0-9]{1,4}|10000)$/);
const sha256 = (path) => createHash("sha256").update(readFileSync(path)).digest("hex");
const delay = (ms) => new Promise((done) => setTimeout(done, ms));
const report = { status: "running", displayPhases: [], runs: [] };
let helper;
let app;
let origin;
let asynchronousError;
let log = "";
const interrupted = (signal) => { asynchronousError = new Error(`Interrupted by ${signal}`); };
process.on("SIGINT", interrupted);
process.on("SIGTERM", interrupted);

async function until(check, label, timeout = 10_000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    if (asynchronousError) throw asynchronousError;
    const result = await check();
    if (result) return result;
    await delay(50);
  }
  throw new Error(`Timed out: ${label}`);
}
function sameInventory(displays) {
  return displays.map(({ id, main, bounds, mode, backingScale, mirrorOf }) =>
    ({ id, main, bounds, mode, backingScale, mirrorOf })).sort((a, b) => a.id - b.id);
}
async function closeApp() {
  if (origin) {
    try { await fetch(origin + "/quit", { signal: AbortSignal.timeout(2000) }); } catch {}
    origin = undefined;
  }
  if (app && app.exitCode === null) {
    for (let i = 0; i < 50 && app.exitCode === null; ++i) await delay(100);
    if (app.exitCode === null) {
      try { process.kill(-app.pid, "SIGTERM"); } catch {}
      for (let i = 0; i < 20 && app.exitCode === null; ++i) await delay(100);
    }
    assert.notEqual(app.exitCode, null, "fixture app must exit before display cleanup");
  }
  app = undefined;
}
function parseHelperOutput(stream) {
  let buffer = "";
  stream.on("data", (chunk) => {
    buffer += chunk;
    let newline;
    while ((newline = buffer.indexOf("\n")) !== -1) {
      const line = buffer.slice(0, newline);
      buffer = buffer.slice(newline + 1);
      try { if (line.trim()) report.displayPhases.push(JSON.parse(line)); }
      catch (error) { asynchronousError = error; }
    }
  });
}
function geometryMatches(state, display) {
  const native = state.native;
  const viewport = state.viewport;
  if (!state.ready || !native?.viewPresent || !viewport) return false;
  const sdkBounds = state.displays.find(({ id }) => id === native.screenID)?.bounds;
  const cgBounds = native.screenCGBounds;
  const sameBounds = sdkBounds && cgBounds &&
    ["x", "y", "width", "height"].every((key) => sdkBounds[key] === cgBounds[key]);
  const nativeScreenY = native.primaryCGBounds.height - native.screenFrame.y - native.screenFrame.height;
  const scale = display.backingScale;
  return native.screenID === display.id && native.backingScaleFactor === scale &&
    sameBounds && nativeScreenY === cgBounds.y && native.screenFrame.x === cgBounds.x &&
    native.screenFrame.width === cgBounds.width && native.screenFrame.height === cgBounds.height &&
    viewport.dpr === scale && native.viewWindowMatches && native.superviewIsContent && !native.viewHidden &&
    viewport.width === native.contentBounds.width && viewport.height === native.contentBounds.height &&
    native.viewFrame.width === native.contentBounds.width && native.viewFrame.height === native.contentBounds.height &&
    native.viewBackingBounds.width === native.contentBounds.width * scale &&
    native.viewBackingBounds.height === native.contentBounds.height * scale;
}
function assertPresentation(native) {
  // Mirror mode deliberately parks the NSView offscreen; its layer continues
  // presenting at the content origin. Inspect the renderer's explicit flag.
  const position = native.mirrorModeEnabled ? native.layerPosition : native.viewFrame;
  assert.equal(position.x, native.contentBounds.x);
  assert.equal(position.y, native.contentBounds.y);
  assert.equal(native.layerBounds.width, native.contentBounds.width);
  assert.equal(native.layerBounds.height, native.contentBounds.height);
}

try {
  assert(existsSync(join(devkit, "native-devkit.json")), `Build the native devkit first: ${devkit}`);
  const manifest = JSON.parse(readFileSync(join(devkit, "native-devkit.json"), "utf8"));
  const version = manifest.product?.version;
  assert.equal(typeof version, "string");
  report.electrobunVersion = version;
  report.devkitManifestSha256 = sha256(join(devkit, "native-devkit.json"));
  report["window_display_readiness.hSha256"] = sha256(join(packageDir,
    "src/native/macos/window_display_readiness.h"));
  for (const [source, output, args] of [
    ["window_display_probe.m", helperPath, ["-framework", "CoreGraphics"]],
    ["window_geometry_observer.m", observerPath, ["-dynamiclib", "-framework", "QuartzCore"]],
  ]) {
    const sourcePath = join(packageDir, "src/native/macos", source);
    execFileSync("xcrun", ["clang", "-fobjc-arc", "-fblocks", "-framework", "Cocoa",
      ...args, sourcePath, "-o", output], { timeout: 120_000, stdio: "inherit" });
    report[source + "Sha256"] = sha256(sourcePath);
  }
  const sourceFixture = join(packageDir, "test-apps/macos-window-input");
  const pragma = readFileSync(join(packageDir, "hutch.config.ts"), "utf8").split(/\r?\n/, 1)[0];
  assert.match(pragma, /^\/\/ @hutch cli=\S+ cottontail=\S+$/);
  const bundles = new Map();
  // Build before attaching the temporary display, so dependency work does not
  // keep it alive or consume the helper's bounded lifetime.
  for (const runtime of runtimes) {
    const fixture = join(temporary, runtime);
    mkdirSync(join(fixture, "src"), { recursive: true });
    for (const file of ["package.json", "electrobun.config.ts", "src/main.ts"])
      copyFileSync(join(sourceFixture, file), join(fixture, file));
    const config = readFileSync(join(sourceFixture, "hutch.config.ts"), "utf8").split(/\r?\n/).slice(1).join("\n");
    writeFileSync(join(fixture, "hutch.config.ts"), pragma + "\n" + config);
    execFileSync(selectHutchBinary(), ["electrobun", "build", "--env=dev"], {
      cwd: fixture, stdio: "inherit", timeout: 120_000,
      env: { ...process.env, HUTCH_ELECTROBUN_DEVKIT_ROOT: devkit,
        ELECTROBUN_WINDOW_INPUT_RUNTIME: runtime, ELECTROBUN_WINDOW_INPUT_SDK_VERSION: version },
    });
    const build = join(fixture, "build", `dev-macos-${process.arch}`);
    const name = readdirSync(build).find((name) => name.endsWith(".app"));
    assert(name, "Hutch must produce an app bundle");
    bundles.set(runtime, join(build, name));
  }
  report.fixtureSha256 = sha256(join(sourceFixture, "src/main.ts"));
  helper = spawn(helperPath, ["--execute", ...(placementDelay ? [placementDelay] : [])],
    { stdio: ["pipe", "pipe", "pipe"] });
  helper.on("error", (error) => { asynchronousError = error; });
  helper.stdin.on("error", (error) => { asynchronousError = error; });
  helper.stderr.on("data", (chunk) => { log += chunk; });
  parseHelperOutput(helper.stdout);
  const startup = await until(() => {
    const failure = report.displayPhases.find(({ phase }) => phase === "error");
    if (failure) throw new Error(failure.message);
    const result = report.displayPhases.find(({ phase }) => ["ready", "unsupported"].includes(phase));
    if (!result && helper.exitCode !== null) throw new Error(`Display helper exited ${helper.exitCode}: ${log}`);
    return result;
  }, "temporary display creation", 40_000);
  if (startup.phase === "unsupported") {
    report.status = "skipped";
    report.skipReason = startup.reason;
  } else {
    assert.equal(startup.configureError, 0);
    const virtual = startup.displays.find(({ id }) => id === startup.virtualDisplayID);
    const primary = startup.displays.find(({ main }) => main);
    assert(virtual && primary, "both real displays must be enumerated");
    assert.equal(virtual.mirrorOf, 0, "temporary display must extend the desktop");
    assert.deepEqual([primary.backingScale, virtual.backingScale].sort(), [1, 2]);
    assert.equal(virtual.mode.pixelWidth, virtual.mode.width * virtual.backingScale);
    for (const runtime of runtimes) {
      const bundle = bundles.get(runtime);
      const macos = join(bundle, "Contents/MacOS");
      const run = { runtime, wrapperSha256: sha256(join(macos, "libNativeWrapper.dylib")),
        coreSha256: sha256(join(macos, "libElectrobunCore.dylib")), stages: [] };
      report.runs.push(run);
      const readyFile = join(temporary, runtime + "-ready.json");
      app = spawn(join(macos, "launcher"), [], {
        cwd: macos, detached: true, stdio: ["ignore", "pipe", "pipe"],
        env: { ...process.env, ELECTROBUN_WINDOW_INPUT_READY_FILE: readyFile,
          ELECTROBUN_WINDOW_GEOMETRY_OBSERVER: observerPath },
      });
      app.on("error", (error) => { asynchronousError = error; });
      app.stdout.on("data", (chunk) => { log += chunk; });
      app.stderr.on("data", (chunk) => { log += chunk; });
      await until(() => {
        if (app.exitCode !== null) throw new Error(`Fixture exited ${app.exitCode}: ${log}`);
        if (!existsSync(readyFile)) return false;
        try { origin = JSON.parse(readFileSync(readyFile, "utf8")).origin; return origin; } catch { return false; }
      }, runtime + " startup");
      const status = async (path = "/status") => {
        const response = await fetch(origin + path, { signal: AbortSignal.timeout(4000) });
        assert(response.ok);
        return response.json();
      };
      async function stable(display, expected, label, callback) {
        await until(async () => {
          const state = await status();
          run.lastObserved = state;
          return geometryMatches(state, display) ? state : false;
        }, label);
        await delay(200);
        const settled = await status();
        assert(geometryMatches(settled, display), label + " remains stable");
        assertPresentation(settled.native);
        assert.deepEqual(settled.frame, expected, label + " uses global desktop coordinates");
        const nativeY = settled.native.primaryCGBounds.height - settled.native.windowFrame.y - settled.native.windowFrame.height;
        assert.equal(nativeY, expected.y, label + " native position matches global Y");
        if (callback) {
          const event = settled[callback].at(-1);
          assert(event, label + " delivers its native callback");
          assert.equal(event.x, expected.x);
          assert.equal(event.y, expected.y);
          if (callback === "resizes") {
            assert.equal(event.width, expected.width);
            assert.equal(event.height, expected.height);
          }
        }
        run.stages.push({ label, state: settled });
        return settled;
      }
      const initialFrame = { x: 200, y: 200, width: 600, height: 400 };
      const initial = await stable(primary, initialFrame, "initial display");
      const virtualFrame = { x: virtual.bounds.x + 100, y: virtual.bounds.y + 100, width: 600, height: 400 };
      const transitionBaseline = initial.native.notifications;
      for (let cycle = 1; cycle <= 2; ++cycle) {
        for (const [display, frame, label] of [
          [virtual, virtualFrame, `cycle ${cycle} other scale`],
          [primary, initialFrame, `cycle ${cycle} original scale`],
        ]) {
          await status(`/position?x=${frame.x}&y=${frame.y}`);
          const state = await stable(display, frame, label, "moves");
          assert.equal(state.native.notifications.resize, transitionBaseline.resize,
            "moving between scales must exercise screen/backing callbacks without a resize");
        }
      }
      const afterTransitions = run.stages.at(-1).state.native.notifications;
      assert(afterTransitions.screen >= transitionBaseline.screen + 4);
      assert(afterTransitions.backing >= transitionBaseline.backing + 4);
      // Also cover setFrame from either display and setSize preserving its top
      // edge; their move/resize callbacks must agree with getFrame and Screen.
      const resizedFrame = { x: virtual.bounds.x + 120, y: virtual.bounds.y + 130, width: 640, height: 420 };
      await status(`/frame?${new URLSearchParams(resizedFrame)}`);
      await stable(virtual, resizedFrame, "setFrame across displays", "resizes");
      const smallerFrame = { ...resizedFrame, width: 620, height: 410 };
      await status(`/size?width=${smallerFrame.width}&height=${smallerFrame.height}`);
      await stable(virtual, smallerFrame, "setSize preserves top edge", "resizes");
      const restoredFrame = { x: 220, y: 240, width: 600, height: 400 };
      await status(`/frame?${new URLSearchParams(restoredFrame)}`);
      await stable(primary, restoredFrame, "setFrame returns to primary", "resizes");
      const virtualState = run.stages[1].state;
      const sdkDisplay = virtualState.displays.find(({ id }) => id === virtual.id);
      assert.deepEqual(sdkDisplay.bounds, virtualState.native.screenCGBounds,
        "Screen and current WindowServer coordinates use the same basis");
      assert.equal(sdkDisplay.scaleFactor, virtual.backingScale);
      delete run.lastObserved;
      await closeApp();
    }
    report.status = "passed";
  }
} catch (error) {
  report.status = "failed";
  report.error = error.stack ?? String(error);
  process.exitCode = 1;
} finally {
  asynchronousError = undefined;
  try { await closeApp(); } catch (error) { report.cleanupError = String(error); report.status = "failed"; }
  if (helper && helper.exitCode === null) {
    if (!helper.stdin.writableEnded) helper.stdin.end("\n");
    try { await until(() => helper.exitCode !== null, "temporary display cleanup", 15_000); }
    catch (error) { report.cleanupError = String(error); report.status = "failed"; }
  }
  if (helper) {
    report.helperExitCode = helper.exitCode;
    try {
      const original = report.displayPhases.find(({ phase }) => phase === "before").displays;
      const final = JSON.parse(execFileSync(helperPath, ["--status"], { encoding: "utf8", timeout: 10_000 })).displays;
      // Preserve the fresh post-exit inventory even when the helper reports a
      // teardown failure, so ownership/removal delays remain diagnosable.
      report.finalDisplays = final;
      assert.deepEqual(sameInventory(final), sameInventory(original), "original display configuration must be restored");
      report.originalDisplaysRestored = true;
      assert.equal(helper.exitCode, 0, "display helper must complete cleanup successfully");
    } catch (error) { report.cleanupError = String(error); report.status = "failed"; }
  }
  if (report.status === "failed") process.exitCode = 1;
  if (process.env.ELECTROBUN_WINDOW_DISPLAY_REPORT)
    writeFileSync(process.env.ELECTROBUN_WINDOW_DISPLAY_REPORT, JSON.stringify({ ...report, log }, null, 2));
  console.log(JSON.stringify(report, null, 2));
  rmSync(temporary, { recursive: true, force: true });
  process.off("SIGINT", interrupted);
  process.off("SIGTERM", interrupted);
}
