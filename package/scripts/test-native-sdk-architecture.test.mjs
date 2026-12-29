import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync, readFileSync, realpathSync, renameSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import test from "node:test";
import { kitchenBuildEnvironment } from "./native-sdk-build-environment.mjs";
import { GO_VERSION } from "../src/shared/go-version.ts";
import { RUST_VERSION } from "../src/shared/rust-version.ts";
import {
  findNativeSdkEntry, nativeSdkBuildEnvironment, nativeSdkEnvironment, runNativeSdkCommand, verifyNativeSdkReleaseCore,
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

function compilerFixture(t, platform = "win32", arch = platform === "win32" ? "arm64" : "x64") {
  const root = realpathSync(fixture(t));
  const windows = platform === "win32";
  const toolchains = { rust: { defaultVersion: RUST_VERSION }, go: { defaultVersion: GO_VERSION } };
  const devkit = { platform, arch, manifest: { toolchains } };
  const environment = Object.freeze({
    GITHUB_ACTIONS: "true", ELECTROBUN_BUILD_ARCH: arch, ELECTROBUN_KITCHEN_MAIN_PROCESS: "rust",
    ...(windows
      ? { HUTCH_BINARY: "D:\\tools\\hutch.exe", Path: "D:\\MSVC;C:\\Windows", LIB: "D:\\lib" }
      : { HUTCH_BINARY: "/Users/runner/.hutch/bin/hutch-canary", PATH: "/usr/local/bin:/usr/bin", Path: "unrelated" }),
  });
  const triple = windows ? `${arch === "x64" ? "x86_64" : "aarch64"}-pc-windows-msvc` : "x86_64-apple-darwin";
  const reports = {
    rustc: `rustc ${RUST_VERSION} (abc)\r\nhost: ${triple}\r\n`,
    cargo: `cargo ${RUST_VERSION} (abc)\r\nhost: ${triple}\r\n`,
    go: `go version go${GO_VERSION} ${windows ? "windows" : "darwin"}/${arch === "x64" ? "amd64" : "arm64"}\r\n`,
  };
  const probes = [];
  const bin = sdk => join(root, "vendors", sdk, "bin");
  const executable = name => join(bin(name === "go" ? "go" : "rust"), windows ? `${name}.exe` : name);
  const binary = Buffer.alloc(windows ? 70 : 32);
  if (windows) {
    binary.writeUInt16LE(0x5a4d);
    binary.writeUInt32LE(64, 0x3c);
    binary.writeUInt32LE(0x4550, 64);
    binary.writeUInt16LE(arch === "x64" ? 0x8664 : 0xaa64, 68);
  } else {
    binary.writeUInt32LE(0xfeedfacf);
    binary.writeUInt32LE(0x01000007, 4); // CPU_TYPE_X86_64
  }
  for (const [sdk, { defaultVersion }] of Object.entries(toolchains)) {
    mkdirSync(bin(sdk), { recursive: true });
    writeFileSync(join(bin(sdk), "..", `.${sdk}-version`), defaultVersion);
  }
  for (const name of Object.keys(reports)) writeFileSync(executable(name), binary);
  const run = (path, args, options) => {
    probes.push({ path, args, options });
    return { status: 0, stdout: reports[basename(path, ".exe")] };
  };
  return { root, devkit, environment, reports, probes, bin, executable, run };
}

function kitchenCompilerFixture(t) {
  const tools = compilerFixture(t, "win32", "x64");
  const { root } = tools;
  const dist = join(root, "dist");
  const manifest = JSON.parse(readFileSync(new URL("./fixtures/native-devkit.macos-arm64.json", import.meta.url), "utf8"));
  manifest.target = { os: "win", arch: "x64" };
  Object.assign(manifest.toolchains, tools.devkit.manifest.toolchains);
  writeFileSync(join(root, "package.json"), JSON.stringify({ version: manifest.product.version }));
  const { runtime, sdks } = manifest.layout;
  mkdirSync(join(dist, sdks.javascript.preload), { recursive: true });
  for (const path of [...Object.values(runtime).flat(), ...Object.values(sdks.javascript.exports),
    sdks.javascript.main, sdks.javascript.browser, sdks.javascript.config, sdks.zig.entrypoint,
    sdks.rust.manifest, sdks.go.manifest, sdks.odin.entrypoint]) {
    mkdirSync(dirname(join(dist, path)), { recursive: true });
    writeFileSync(join(dist, path), "fixture");
  }
  writeFileSync(join(dist, sdks.go.manifest), "module electrobun\n\ngo 1.26.0\n");
  const save = () => writeFileSync(join(dist, "native-devkit.json"), JSON.stringify(manifest));
  save();
  const environment = Object.freeze({ ...tools.environment, HUTCH_ELECTROBUN_DEVKIT_ROOT: dist });
  return { ...tools, environment, platform: "win32", arch: "x64", save, manifest };
}

test("Windows x64 Kitchen offers only the selected verified SDK, including through the Namespace vendor junction", t => {
  const tools = kitchenCompilerFixture(t);
  const { root, environment, probes, bin } = tools;
  const vendors = join(root, "vendors");
  assert.deepEqual(kitchenBuildEnvironment(environment, tools), { ...environment, Path: `${bin("rust")};${environment.Path}` });
  assert.equal(nativeSdkBuildEnvironment(environment, tools.devkit, tools), environment);
  assert.equal(probes.splice(0).length, 2);

  const cache = join(root, "cache volume");
  const mounted = join(cache, "package", "vendors");
  mkdirSync(dirname(mounted), { recursive: true });
  renameSync(vendors, mounted);
  symlinkSync(mounted, vendors, "junction");
  const cached = { ...environment, NSC_CACHE_PATH: cache, ELECTROBUN_NAMESPACE_BUILD_CACHE: "1" };
  for (const sdk of ["rust", "go"]) {
    const variant = { ...cached, ELECTROBUN_KITCHEN_MAIN_PROCESS: sdk };
    const inherited = Object.freeze({ ...variant, GoRoot: "old" });
    const build = kitchenBuildEnvironment(inherited, tools);
    const directory = join(mounted, sdk, "bin");
    assert.deepEqual(build, { ...variant, Path: `${directory};${variant.Path}`,
      ...(sdk === "go" ? { GOENV: "off", GOWORK: "off", GOTOOLCHAIN: "local" } : { GoRoot: "old" }) });
    assert.deepEqual(probes.splice(0).map(({ path }) => path),
      (sdk === "go" ? ["go.exe"] : ["rustc.exe", "cargo.exe"]).map(name => join(directory, name)));
  }
  for (const env of [environment, { ...cached, NSC_CACHE_PATH: undefined }, { ...cached, NSC_CACHE_PATH: join(root, "dist") }]) {
    assert.equal(kitchenBuildEnvironment(env, tools), env);
  }
  const binRoot = join(mounted, "rust", "bin");
  const other = join(cache, "other");
  renameSync(binRoot, other);
  symlinkSync(other, binRoot, "junction");
  assert.equal(kitchenBuildEnvironment(cached, tools), cached);
  assert.deepEqual(probes, []);
});

test("Windows x64 Kitchen leaves non-CI, overrides, alternate devkits and mismatched build inputs alone", t => {
  const tools = kitchenCompilerFixture(t);
  const { root, environment, probes, manifest, save, executable, reports } = tools;
  for (const changes of [
    { GITHUB_ACTIONS: undefined }, { ELECTROBUN_BUILD_ARCH: "arm64" }, { ELECTROBUN_KITCHEN_MAIN_PROCESS: "zig" },
    { HUTCH_BINARY: "hutch" }, { Path: "" }, { PATH: "other" }, { Electrobun_Rustc: "custom" },
    { HUTCH_ELECTROBUN_DEVKIT_ROOT: root }, { HUTCH_ELECTROBUN_DEVKIT_ROOT: undefined },
    { ELECTROBUN_NAMESPACE_BUILD_CACHE: "1", NSC_CACHE_PATH: root },
  ]) {
    const env = { ...environment, ...changes };
    assert.equal(kitchenBuildEnvironment(env, tools), env);
  }
  for (const changes of [{ platform: "darwin" }, { arch: "arm64" }]) {
    assert.equal(kitchenBuildEnvironment(environment, { ...tools, ...changes }), environment);
  }
  for (const [object, key, value] of [[manifest.product, "version", "0.0.1"], [manifest.target, "arch", "arm64"],
    [manifest.target, "os", "linux"], [manifest.toolchains.rust, "defaultVersion", "0.0.1"]]) {
    const saved = object[key];
    object[key] = value;
    save();
    assert.equal(kitchenBuildEnvironment(environment, tools), environment);
    object[key] = saved;
  }
  save();
  const rustc = readFileSync(executable("rustc"));
  rustc.writeUInt16LE(0xaa64, 68);
  writeFileSync(executable("rustc"), rustc);
  assert.equal(kitchenBuildEnvironment(environment, tools), environment);
  assert.deepEqual(probes, []);
  const go = { ...environment, ELECTROBUN_KITCHEN_MAIN_PROCESS: "go", GOROOT: "original" };
  reports.go = reports.go.replace("amd64", "arm64");
  assert.equal(kitchenBuildEnvironment(go, tools), go);
  assert.equal(probes.length, 1);
});

test("Windows ARM64 builds offer only the matching callback toolchain to Hutch and keep original launch environments", (t) => {
  const tools = compilerFixture(t);
  const { environment, devkit, probes, bin, executable } = tools;
  for (const renderer of ["native", "cef"]) {
    const variant = { ...environment, ELECTROBUN_KITCHEN_RENDERER: renderer };
    const rust = nativeSdkBuildEnvironment(variant, devkit, tools);
    assert.deepEqual(rust, { ...variant, Path: `${bin("rust")};${variant.Path}` });
    assert.deepEqual(probes.splice(0).map(({ path, args, options }) => [path, args, options.env]),
      [[executable("rustc"), ["-vV"], rust], [executable("cargo"), ["-Vv"], rust]]);

    const { Path, ...rest } = variant;
    const go = { ...rest, PATH: Path, ELECTROBUN_KITCHEN_MAIN_PROCESS: "go" };
    const inherited = Object.freeze({ ...go, GoRoot: "D:\\stale", goenv: "file", GOTOOLCHAIN: "auto", GOARCH: "amd64",
      GOFLAGS: "-tags=test", GoWork: "workspace", CGO_ENABLED: "0" });
    const build = nativeSdkBuildEnvironment(inherited, devkit, tools);
    assert.deepEqual(build, { ...go, PATH: `${bin("go")};${Path}`, GOENV: "off", GOWORK: "off", GOTOOLCHAIN: "local" });
    assert.deepEqual(probes.splice(0).map(({ path, args, options }) => [path, args, options.env]),
      [[executable("go"), ["version"], build]]);
    const launch = nativeSdkEnvironment(inherited, tools.root, "Window resize event (Go)");
    assert.equal(launch.PATH, Path);
    assert.equal(launch.GoRoot, "D:\\stale");
    assert.equal(launch.GOTOOLCHAIN, "auto");
  }
});

// A Windows drive prefix contains the POSIX PATH separator. Exercise real
// temporary directories for the Intel Mac fixtures on macOS and Linux.
const posixFixture = { skip: process.platform === "win32" && "Requires POSIX compiler paths" };

test("Intel Mac SDK builds offer pinned Mach-O compilers only to their own build", posixFixture, (t) => {
  const tools = compilerFixture(t, "darwin");
  const { environment, devkit, probes, bin, executable } = tools;
  for (const renderer of ["native", "cef"]) {
    const variant = Object.freeze({ ...environment, ELECTROBUN_KITCHEN_RENDERER: renderer });
    const rust = nativeSdkBuildEnvironment(variant, devkit, tools);
    assert.deepEqual(rust, { ...variant, PATH: `${bin("rust")}:${variant.PATH}` });
    assert.deepEqual(probes.splice(0).map(({ path, args, options }) => [path, args, options.env]),
      [[executable("rustc"), ["-vV"], rust], [executable("cargo"), ["-Vv"], rust]]);
    const go = { ...variant, HUTCH_BINARY: "", HUTCH_LAUNCHER_PATH: variant.HUTCH_BINARY,
      ELECTROBUN_KITCHEN_MAIN_PROCESS: "go", GoRoot: "unrelated" };
    const inherited = Object.freeze({ ...go, GOROOT: "/stale", GOTOOLCHAIN: "auto", GOARCH: "arm64", GOFLAGS: "-race" });
    const build = nativeSdkBuildEnvironment(inherited, devkit, tools);
    assert.deepEqual(build, { ...go, PATH: `${bin("go")}:${variant.PATH}`, GOENV: "off", GOWORK: "off", GOTOOLCHAIN: "local" });
    assert.deepEqual(probes.splice(0).map(({ path, args, options }) => [path, args, options.env]),
      [[executable("go"), ["version"], build]]);
    const launch = nativeSdkEnvironment(inherited, tools.root, "Window resize event (Go)");
    assert.equal(launch.PATH, variant.PATH);
    assert.equal(launch.GOROOT, "/stale");
    assert.equal(launch.GOTOOLCHAIN, "auto");
  }
});

test("Intel Mac reuse rejects other targets, invalid inputs and ARM binaries before probing", posixFixture, (t) => {
  const tools = compilerFixture(t, "darwin");
  const { environment, devkit, probes, bin, executable } = tools;
  for (const changes of [
    { GITHUB_ACTIONS: "false" }, { ELECTROBUN_BUILD_ARCH: "arm64" }, { ELECTROBUN_KITCHEN_MAIN_PROCESS: "zig" },
    { HUTCH_BINARY: "hutch", HUTCH_LAUNCHER_PATH: environment.HUTCH_BINARY }, { HUTCH_BINARY: "D:\\tools\\hutch.exe" },
    { PATH: "" }, { PATH: undefined }, { CARGO: "override" }, { ELECTROBUN_RUSTC: "override" },
    { ELECTROBUN_KITCHEN_MAIN_PROCESS: "go", ELECTROBUN_GO: "override" },
  ]) {
    const env = { ...environment, ...changes };
    assert.equal(nativeSdkBuildEnvironment(env, devkit, tools), env);
  }
  assert.equal(nativeSdkBuildEnvironment(environment, { ...devkit, platform: "linux" }, tools), environment);
  const arm = { ...environment, ELECTROBUN_BUILD_ARCH: "arm64" };
  assert.equal(nativeSdkBuildEnvironment(arm, { ...devkit, arch: "arm64" }, tools), arm);
  const go = { ...environment, ELECTROBUN_KITCHEN_MAIN_PROCESS: "go" };
  devkit.manifest.toolchains.go.defaultVersion = "0.0.1";
  assert.equal(nativeSdkBuildEnvironment(go, devkit, tools), go);
  devkit.manifest.toolchains.go.defaultVersion = GO_VERSION;
  writeFileSync(join(bin("go"), "..", ".go-version"), "0.0.1");
  assert.equal(nativeSdkBuildEnvironment(go, devkit, tools), go);
  const binary = readFileSync(executable("rustc"));
  binary.writeUInt32LE(0x0100000c, 4); // CPU_TYPE_ARM64
  writeFileSync(executable("rustc"), binary);
  assert.equal(nativeSdkBuildEnvironment(environment, devkit, tools), environment);
  assert.deepEqual(probes, []);
});

test("compiler reuse skips other SDKs, hosts, local invocations, ambiguous paths and explicit compiler overrides without probing", (t) => {
  const tools = compilerFixture(t);
  const { environment, devkit, probes } = tools;
  for (const changes of [
    { ELECTROBUN_KITCHEN_MAIN_PROCESS: "zig" }, { ELECTROBUN_KITCHEN_MAIN_PROCESS: "odin" },
    { GITHUB_ACTIONS: undefined }, { ELECTROBUN_BUILD_ARCH: "x64" }, { HUTCH_BINARY: "hutch" },
    { PATH: "C:\\ambiguous" }, { Path: "" }, { Electrobun_Cargo: "override" }, { RUSTC: "override" },
    { ELECTROBUN_KITCHEN_MAIN_PROCESS: "go", ELECTROBUN_GO: "override" },
  ]) {
    const env = { ...environment, ...changes };
    assert.equal(nativeSdkBuildEnvironment(env, devkit, tools), env);
  }
  for (const changes of [{ platform: "darwin" }, { platform: "linux" }, { arch: "x64" }]) {
    assert.equal(nativeSdkBuildEnvironment(environment, { ...devkit, ...changes }, tools), environment);
  }
  devkit.manifest.toolchains.rust.defaultVersion = "0.0.1";
  assert.equal(nativeSdkBuildEnvironment(environment, devkit, tools), environment);
  assert.deepEqual(probes, []);
});

test("missing stamps or binaries and same-version x64 compilers fall back before running the affected executable", (t) => {
  const tools = compilerFixture(t);
  const { environment, devkit, probes, bin, executable } = tools;
  const go = { ...environment, ELECTROBUN_KITCHEN_MAIN_PROCESS: "go" };
  const stamp = join(bin("go"), "..", ".go-version");
  writeFileSync(stamp, "0.0.1");
  assert.equal(nativeSdkBuildEnvironment(go, devkit, tools), go);
  rmSync(stamp);
  assert.equal(nativeSdkBuildEnvironment(go, devkit, tools), go);
  const x64 = readFileSync(executable("rustc"));
  x64.writeUInt16LE(0x8664, 68);
  writeFileSync(executable("rustc"), x64);
  assert.equal(nativeSdkBuildEnvironment(environment, devkit, tools), environment);
  rmSync(executable("rustc"));
  assert.equal(nativeSdkBuildEnvironment(environment, devkit, tools), environment);
  assert.deepEqual(probes, []);
});

function checkFailedProbes(t, platform) {
  const tools = compilerFixture(t, platform);
  const { devkit, reports } = tools;
  for (const name of Object.keys(reports)) {
    const sdk = name === "go" ? "go" : "rust";
    const env = Object.freeze({ ...tools.environment, ELECTROBUN_KITCHEN_MAIN_PROCESS: sdk, GOROOT: "stale" });
    const version = devkit.manifest.toolchains[sdk].defaultVersion;
    const otherHost = platform === "win32"
      ? reports[name].replace(/aarch64|arm64/, "x86_64")
      : reports[name].replace(/x86_64|amd64/, "arm64");
    for (const result of [
      { status: 0, stdout: reports[name].replace(version, version + "0") },
      { status: 0, stdout: otherHost },
      { status: 1, stdout: reports[name] }, { error: new Error("timeout") },
    ]) {
      let probed = false;
      const run = (path, ...args) => {
        if (path !== tools.executable(name)) return tools.run(path, ...args);
        probed = true;
        return result;
      };
      assert.equal(nativeSdkBuildEnvironment(env, devkit, { root: tools.root, run }), env);
      assert.ok(probed, name);
    }
  }
}

test("failed probes or mismatched versions and hosts preserve all of Hutch's original inputs", t => checkFailedProbes(t, "win32"));
test("Intel Mac probe failures and mismatched pins or hosts leave the build unchanged", posixFixture, t => checkFailedProbes(t, "darwin"));

function packagedFixture(root, target, bundle = "ElectrobunKitchenSink(zig-native)-dev") {
  const os = { darwin: "macos", linux: "linux", win32: "win" }[target.platform];
  const targetRoot = join(root, `dev-${os}-${target.arch}`);
  const contents = target.platform === "darwin" ? join(targetRoot, `${bundle}.app`, "Contents") : join(targetRoot, bundle);
  const executables = join(contents, target.platform === "darwin" ? "MacOS" : "bin");
  mkdirSync(executables, { recursive: true });
  const entry = join(executables, target.platform === "win32" ? "main.exe" : "main");
  const launcher = join(executables, target.platform === "win32" ? "launcher.exe" : "launcher");
  const core = join(executables, target.coreLibrary);
  writeFileSync(entry, "packaged");
  writeFileSync(launcher, "launcher");
  writeFileSync(core, "release Core");
  return { targetRoot, entry, launcher, core };
}

test("packaged entry discovery distinguishes actual Zig install/bin output on Linux and Windows", (t) => {
  const root = fixture(t);
  for (const platform of ["linux", "win32", "darwin"]) {
    const variant = join(root, platform);
    const target = { platform, arch: "arm64", coreLibrary: { darwin: "libElectrobunCore.dylib", linux: "libElectrobunCore.so", win32: "ElectrobunCore.dll" }[platform] };
    const os = { darwin: "macos", linux: "linux", win32: "win" }[platform];
    // Exact retained compiler install layout from Hutch buildZigMainExecutable.
    const staging = join(variant, `dev-${os}-arm64`, ".electrobun-zig-main", `${os}-arm64`, "install", "bin");
    mkdirSync(staging, { recursive: true });
    writeFileSync(join(staging, platform === "win32" ? "main.exe" : "main"), "compiler output");
    assert.throws(() => findNativeSdkEntry(variant, target), /found 0/);
    const { entry } = packagedFixture(variant, target);
    assert.equal(findNativeSdkEntry(variant, target), entry);
    // A second real bundle must still fail; selecting the first is not safe.
    packagedFixture(variant, target, "DuplicateApp-dev");
    assert.throws(() => findNativeSdkEntry(variant, target), /found 2/);
  }
});

test("packaged entry discovery requires the requested target, launcher and manifest-named Core", (t) => {
  const root = fixture(t);
  const target = { platform: "linux", arch: "arm64", coreLibrary: "libElectrobunCore.so" };
  packagedFixture(root, { ...target, arch: "x64" });
  assert.throws(() => findNativeSdkEntry(root, target), /dev-linux-arm64/);
  const { entry, launcher, core } = packagedFixture(root, target);
  assert.equal(findNativeSdkEntry(root, target), entry);
  for (const path of [launcher, core]) {
    const original = readFileSync(path, "utf8");
    rmSync(path);
    assert.throws(() => findNativeSdkEntry(root, target), /found 0/);
    writeFileSync(path, original);
  }
  assert.throws(() => findNativeSdkEntry(root, { ...target, coreLibrary: "unrelated.so" }), /found 0/);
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

test("renderer output cannot split a native pass marker across pipes", async (t) => {
  const root = fixture(t);
  const log = join(root, "interleaved.log");
  const result = await runNativeSdkCommand(process.execPath, ["-e", String.raw`
    process.stderr.write('[kitchen zig] completed test: resize -> ');
    setTimeout(() => console.log('[webview:1] resize'), 75);
    setTimeout(() => process.stderr.write('passed\n'), 150);
  `], { cwd: root, env: process.env, log, timeoutMs: 5_000 });
  assert.equal(result.exitCode, 0);
  assert.match(result.output, /^\[kitchen zig\] completed test: resize -> passed$/m);
  assert.match(result.output, /^\[webview:1\] resize$/m);
  assert.equal(readFileSync(log, "utf8"), result.output);
});
