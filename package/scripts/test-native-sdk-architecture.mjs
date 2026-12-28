#!/usr/bin/env node

// Exercise the existing native SDK boundary cases against the release devkit.
// Kitchen supplies the real compiled hosts and renderers, but only these named
// ABI/callback/owned-string cases run; this does not rebuild package/dist.
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join, posix, resolve, win32 } from "node:path";
import { fileURLToPath } from "node:url";
import { GO_VERSION } from "../src/shared/go-version.ts";
import { RUST_VERSION } from "../src/shared/rust-version.ts";
import { rustHostTriple, verifyGoToolchain, verifyRustToolchain } from "../src/shared/vendored-toolchain-host.ts";
import { selectHutchBinary } from "./hutch-launcher.mjs";
import { createNativeSdkArchitecturePlan, validateNativeSdkArchitectureOutput } from "./native-sdk-architecture-policy.mjs";
import { verifyArchitectureDevkit, verifyNativeBinaries } from "./verify-architecture-devkit.mjs";
import { assertMachOArchitecture, inspectMachODeploymentTargets } from "./verify-macho-deployment-target.js";
import { assertWindowsBinaryArchitecture } from "./windows-binary-architecture.mjs";

const packageRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const kitchenRoot = resolve(packageRoot, "..", "kitchen");
const renderers = ["native", "cef"];
const hash = (path) => createHash("sha256").update(readFileSync(path)).digest("hex");

export function nativeSdkEnvironment(environment, devkit, testName) {
  const result = { ...environment };
  // Native hosts interpret even an empty selector as a requested test. Remove
  // inherited selectors entirely, including differently cased Windows keys.
  const cleared = new Set(["AUTO_RUN", "AUTO_RUN_TEST_NAME", "AUTO_RUN_CATEGORY", "AUTO_RUN_WGPU", "ELECTROBUN_KITCHEN_COVERAGE"]);
  for (const key of Object.keys(result)) if (cleared.has(key.toUpperCase())) delete result[key];
  result.HUTCH_RUNTIME = "bun";
  result.HUTCH_ELECTROBUN_DEVKIT_ROOT = resolve(devkit);
  result.HUTCH_NO_UPDATE_CHECK = "1";
  result.ELECTROBUN_CI_EXCLUDE_COTTONTAIL = "1";
  if (testName !== undefined) result.AUTO_RUN_TEST_NAME = testName;
  return result;
}

// The Windows ARM64 and Intel Mac release jobs stage these compilers for callback
// tests. Offer one verified bin directory to Hutch's normal version resolver
// for this build only. Zig needs Hutch's own patched distribution.
export function nativeSdkBuildEnvironment(environment, { platform, arch, manifest }, { root = packageRoot, run = spawnSync } = {}) {
  const sdk = environment.ELECTROBUN_KITCHEN_MAIN_PROCESS;
  const windows = platform === "win32";
  const paths = windows ? win32 : posix;
  const supportedHost = windows ? arch === "arm64" : platform === "darwin" && arch === "x64";
  if (!supportedHost || environment.GITHUB_ACTIONS !== "true" ||
    environment.ELECTROBUN_BUILD_ARCH !== arch || !["rust", "go"].includes(sdk) ||
    !paths.isAbsolute(selectHutchBinary(environment))) return environment;

  const keys = Object.keys(environment);
  const keyName = key => windows ? key.toUpperCase() : key;
  const pathKeys = keys.filter(key => keyName(key) === "PATH");
  const override = sdk === "rust" ? /^(?:ELECTROBUN_)?(?:RUSTC|CARGO)$/ : /^ELECTROBUN_GO$/;
  if (keys.some(key => override.test(keyName(key))) || pathKeys.length !== 1 || !environment[pathKeys[0]]) return environment;
  const version = sdk === "rust" ? RUST_VERSION : GO_VERSION;
  if (manifest.toolchains[sdk].defaultVersion !== version) return environment;
  const host = { os: windows ? "win" : "macos", arch };
  try {
    const directory = join(realpathSync(root), "vendors", sdk);
    const bin = join(directory, "bin");
    if (bin.includes(paths.delimiter) || readFileSync(join(directory, `.${sdk}-version`), "utf8").trim() !== version) return environment;
    const env = { ...environment, [pathKeys[0]]: bin + paths.delimiter + environment[pathKeys[0]] };
    const probe = (name, args) => {
      const executable = join(bin, windows ? `${name}.exe` : name);
      if (realpathSync(executable) !== executable) throw new Error("Unexpected compiler path");
      if (windows) assertWindowsBinaryArchitecture(executable, arch);
      else assertMachOArchitecture(inspectMachODeploymentTargets(readFileSync(executable)), arch, executable);
      const result = run(executable, args, { cwd: kitchenRoot, env, encoding: "utf8", windowsHide: true, timeout: 10_000 });
      if (result.error || result.status !== 0) throw new Error("Compiler probe failed");
      return result.stdout;
    };
    if (sdk === "rust") {
      verifyRustToolchain(probe("rustc", ["-vV"]), version, host);
      const cargo = probe("cargo", ["-Vv"]);
      if (!cargo.startsWith(`cargo ${version} `) || cargo.match(/^host: (\S+)\r?$/m)?.[1] !== rustHostTriple(host)) return environment;
    } else {
      // Keep the version probe on the selected Go installation. Hutch sets
      // the actual build target and CGO compiler when compiling the project.
      for (const key of keys) {
        if (/^(?:GOROOT|GOTOOLDIR|GOFLAGS|GOOS|GOARCH|GOARM|GOARM64|GOAMD64|GOENV|GOWORK|GOTOOLCHAIN|GOEXPERIMENT|CGO_ENABLED)$/.test(keyName(key))) delete env[key];
      }
      Object.assign(env, { GOENV: "off", GOWORK: "off", GOTOOLCHAIN: "local" });
      verifyGoToolchain(probe("go", ["version"]), version, host);
    }
    return env;
  } catch {
    // Missing, damaged or mismatched candidates leave Hutch's inputs intact.
    return environment;
  }
}

export function findNativeSdkEntry(root, { platform, arch, coreLibrary }) {
  const operatingSystems = { darwin: "macos", linux: "linux", win32: "win" };
  assert.ok(Object.hasOwn(operatingSystems, platform) && ["x64", "arm64"].includes(arch),
    `Unsupported packaged native target: ${platform}-${arch}`);
  const targetRoot = join(root, `dev-${operatingSystems[platform]}-${arch}`);
  const name = platform === "win32" ? "main.exe" : "main";
  const launcher = platform === "win32" ? "launcher.exe" : "launcher";
  assert.ok(typeof coreLibrary === "string" && coreLibrary.length > 0, "Expected the validated devkit's Core library path");
  const matches = [];
  // Hutch places each bundle immediately inside dev-<os>-<arch>. Zig also
  // retains .electrobun-zig-main/<os>-<arch>/install/bin/main here; recursively
  // looking for bin/main mistakes that compiler output for a second app.
  for (const entry of readdirSync(targetRoot, { withFileTypes: true })) {
    if (!entry.isDirectory()) continue;
    const contents = platform === "darwin" ? join(targetRoot, entry.name, "Contents") : join(targetRoot, entry.name);
    const path = join(contents, platform === "darwin" ? "MacOS" : "bin", name);
    // A packaged host has the launcher and the manifest's Core beside main;
    // compiler output alone cannot establish which app will actually run.
    if (existsSync(path) && existsSync(join(dirname(path), launcher)) &&
      existsSync(join(dirname(path), basename(coreLibrary)))) matches.push(path);
  }
  assert.equal(matches.length, 1,
    `Expected exactly one packaged native ${name} in ${targetRoot}; found ${matches.length}: ${JSON.stringify(matches)}`);
  return matches[0];
}

export function verifyNativeSdkReleaseCore(entry, devkit, manifest) {
  const source = resolve(devkit, manifest.layout.runtime.coreLibrary);
  const bundled = join(dirname(entry), basename(source));
  assert.ok(existsSync(bundled), `Compiled native host is missing its release Core library: ${bundled}`);
  const expectedSha256 = hash(source);
  assert.equal(hash(bundled), expectedSha256, `Compiled native host did not bundle the supplied release Core: ${bundled}`);
  return { source, bundled, sha256: expectedSha256 };
}

// Bound tool startup and GUI execution, retaining output even on a timeout.
// Launch directly so the watchdog owns the compiler/app process group rather
// than a matrix wrapper whose children intentionally create separate groups.
export function runNativeSdkCommand(command, args, { cwd, env, log, timeoutMs }) {
  return new Promise((resolveResult, reject) => {
    const child = spawn(command, args, { cwd, env, stdio: ["ignore", "pipe", "pipe"], detached: process.platform !== "win32", windowsHide: false });
    let output = "";
    // Renderer stdout can arrive halfway through a native stderr marker.
    // Only merge complete lines, preserving each stream's own ordering.
    const partial = new Map();
    let bytes = 0;
    const record = (text) => {
      appendFileSync(log, text);
      output += text;
    };
    let settled = false;
    let timeout;
    let cleanupDeadline;
    let failure;
    const started = Date.now();
    const stop = () => {
      if (!child.pid) return;
      if (process.platform === "win32") {
        spawnSync("taskkill.exe", ["/PID", String(child.pid), "/T", "/F"], { stdio: "ignore", timeout: 10_000 });
      } else {
        try { process.kill(-child.pid, "SIGKILL"); } catch (error) { if (error.code !== "ESRCH") throw error; }
      }
    };
    const finish = (exitCode, signal) => {
      if (settled) return;
      settled = true;
      clearTimeout(timeout);
      clearTimeout(cleanupDeadline);
      process.off("SIGINT", interrupt);
      process.off("SIGTERM", interrupt);
      child.stdout.destroy();
      child.stderr.destroy();
      for (const tail of partial.values()) if (tail) record(tail + "\n");
      if (failure) reject(failure);
      else resolveResult({ exitCode, signal, output, durationMs: Date.now() - started });
    };
    const abort = (error) => {
      if (settled || failure) return;
      failure = error;
      try { stop(); } catch (stopError) { failure = new Error(`${error.message}; cleanup: ${stopError.message}`); }
      cleanupDeadline = setTimeout(() => finish(null, "SIGKILL"), 5_000);
    };
    const interrupt = (signal) => abort(new Error(`Native SDK command interrupted by ${signal}; see ${log}`));
    process.once("SIGINT", interrupt);
    process.once("SIGTERM", interrupt);
    for (const [stream, target] of [[child.stdout, process.stdout], [child.stderr, process.stderr]]) {
      stream.setEncoding("utf8");
      stream.on("data", (chunk) => {
        if (settled || bytes > 16 * 1024 * 1024) return;
        bytes += Buffer.byteLength(chunk);
        target.write(chunk);
        const end = chunk.lastIndexOf("\n") + 1;
        const prefix = partial.get(stream) || "";
        if (end) record(prefix + chunk.slice(0, end));
        partial.set(stream, end ? chunk.slice(end) : prefix + chunk);
        if (bytes > 16 * 1024 * 1024) abort(new Error(`Native SDK output exceeded 16 MiB; see ${log}`));
      });
    }
    child.once("error", (error) => { failure = error; finish(null, null); });
    child.once("close", finish);
    timeout = setTimeout(() => abort(new Error(`Native SDK command timed out after ${timeoutMs}ms; see ${log}`)), timeoutMs);
  });
}

export async function runNativeSdkArchitecture({ devkit = process.env.HUTCH_ELECTROBUN_DEVKIT_ROOT || join(packageRoot, "dist"), diagnosticsRoot = process.env.ELECTROBUN_DIAGNOSTICS_TEMP || tmpdir() } = {}) {
  devkit = resolve(devkit);
  const verifiedDevkit = verifyArchitectureDevkit(devkit);
  const { manifest } = verifiedDevkit;
  const target = { platform: verifiedDevkit.platform, arch: verifiedDevkit.arch };
  const plan = createNativeSdkArchitecturePlan(target);
  mkdirSync(diagnosticsRoot, { recursive: true });
  const diagnostics = mkdtempSync(join(diagnosticsRoot, "electrobun-native-sdk-architecture-"));
  const receipt = { schemaVersion: 1, status: "running", target, devkit,
    manifestSha256: hash(join(devkit, "native-devkit.json")), startedAt: new Date().toISOString(), variants: [], results: [] };
  const save = () => writeFileSync(join(diagnostics, "summary.json"), `${JSON.stringify(receipt, null, 2)}\n`);
  save();
  console.log(`[native-sdk-architecture] Diagnostics: ${diagnostics}`);
  const hutch = selectHutchBinary();
  const sdks = [...new Set(plan.map(({ sdk }) => sdk))];
  const variants = renderers.flatMap((renderer) => sdks.map((sdk) => ({ sdk, renderer, key: `${sdk}-${renderer}` })));
  const environment = nativeSdkEnvironment(process.env, devkit);
  environment.HUTCH_ELECTROBUN_TARGET_ARCH = target.arch;
  try {
    for (const variant of variants) {
      const directory = join(kitchenRoot, "build", "matrix", variant.key);
      // This is the same per-variant build the matrix runner invokes, using
      // Kitchen's existing config. Serial builds share safe compiler caches.
      // Reset output so an old packaged main cannot satisfy architecture proof.
      rmSync(directory, { recursive: true, force: true });
      const variantEnvironment = { ...environment, ELECTROBUN_KITCHEN_MAIN_PROCESS: variant.sdk, ELECTROBUN_KITCHEN_RENDERER: variant.renderer };
      // The first variant also provisions Hutch's managed Zig compiler.
      // Cold downloads on secondary CI runners can exceed ten minutes.
      const timeoutMs = (variant === variants[0] ? 25 : 10) * 60_000;
      const buildEnvironment = nativeSdkBuildEnvironment(variantEnvironment, verifiedDevkit);
      if (buildEnvironment !== variantEnvironment) console.log(`[native-sdk-architecture] Offering verified vendored ${variant.sdk} to Hutch for ${variant.key}`);
      const build = await runNativeSdkCommand(hutch, ["electrobun", "build"],
        { cwd: kitchenRoot, env: buildEnvironment, log: join(diagnostics, `${variant.key}-build.log`), timeoutMs });
      assert.equal(build.exitCode, 0, `${variant.key}: native SDK build failed`);
      assert.equal(build.signal, null, `${variant.key}: native SDK build terminated by a signal`);
      const entry = findNativeSdkEntry(directory, { ...target, coreLibrary: manifest.layout.runtime.coreLibrary });
      const launcher = join(dirname(entry), target.platform === "win32" ? "launcher.exe" : "launcher");
      assert.ok(existsSync(launcher), `Compiled native host is missing its launcher: ${launcher}`);
      const architecture = verifyNativeBinaries(dirname(entry), { ...target, requiredPaths: [basename(entry)] });
      const core = verifyNativeSdkReleaseCore(entry, devkit, manifest);
      receipt.variants.push({ ...variant, entry, architecture, core, buildDurationMs: build.durationMs });
      save();
      for (const testCase of plan.filter(({ sdk }) => sdk === variant.sdk)) {
        const index = receipt.results.length + 1;
        const log = join(diagnostics, `${String(index).padStart(2, "0")}-${variant.key}.log`);
        const result = await runNativeSdkCommand(launcher, [],
          { cwd: dirname(launcher), env: nativeSdkEnvironment(variantEnvironment, devkit, testCase.name), log, timeoutMs: 120_000 });
        const evidence = validateNativeSdkArchitectureOutput({ ...testCase, ...result });
        receipt.results.push({ ...evidence, renderer: variant.renderer, log, durationMs: result.durationMs });
        save();
      }
    }
    assert.equal(receipt.results.length, plan.length * renderers.length, "Every supported SDK case must pass under both renderers");
    receipt.status = "passed";
    console.log(`[native-sdk-architecture] ${receipt.results.length}/${receipt.results.length} boundary cases passed`);
  } catch (error) {
    receipt.status = "failed";
    receipt.error = error.message;
    throw error;
  } finally {
    receipt.finishedAt = new Date().toISOString();
    save();
  }
  return receipt;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const args = process.argv.slice(2);
  if (args.length !== 0 && (args.length !== 2 || args[0] !== "--devkit" || !args[1])) {
    console.error("Usage: node scripts/test-native-sdk-architecture.mjs [--devkit <release-dist>]");
    process.exitCode = 1;
  } else {
    runNativeSdkArchitecture(args.length ? { devkit: args[1] } : {}).catch((error) => {
      console.error(error);
      process.exitCode = 1;
    });
  }
}
