import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { test } from "node:test";
import { win32 } from "node:path";
import { collectWindowsCacheIdentity, parseIdentityArguments, parseWindowsOsBuild } from "./windows-cache-identity.mjs";

function fixture({ root = "C:\\Tools", installation = "C:\\Visual Studio\\2026", env = {}, configured = {},
  native = "x64", tarArchitecture = "x64", missingLocator = false, response } = {}) {
  const environment = { SystemRoot: "C:\\Windows", "ProgramFiles(x86)": "C:\\Program Files (x86)",
    Path: "C:\\ambient", VSCMD_ARG_TGT_ARCH: "x64", INCLUDE: "old include", LIB: "old lib", PRIVATE_SECRET: "never print me", ...env };
  const configuredEnvironment = { ...environment, Path: `${root}\\MSVC`, vslang: "1031", VCToolsVersion: "14.50.35717",
    WindowsSDKVersion: "10.0.26100.0\\", UCRTVersion: "10.0.26100.0\\", ...configured };
  const paths = { where: "C:\\Windows\\System32\\where.exe", cmake: `${root}\\CMake\\cmake.exe`,
    locator: missingLocator ? `${root}\\vswhere.exe` : "C:\\Program Files (x86)\\Microsoft Visual Studio\\Installer\\vswhere.exe",
    compiler: `${root}\\MSVC\\cl.exe`, linker: `${root}\\MSVC\\link.exe`, tar: `${root}\\UCRT64\\tar.exe` };
  const calls = [];
  let loaded = false;
  const options = {
    platform: "win32", processArch: "x64", env: environment,
    exists: path => !missingLocator || path !== "C:\\Program Files (x86)\\Microsoft Visual Studio\\Installer\\vswhere.exe",
    queryNativeArch: ({ env: inherited }) => { assert.equal(inherited, environment); calls.push("native"); return native; },
    loadMsvc: (path, arch, inherited, dependencies) => {
      assert.equal(path, `${installation}\\VC\\Auxiliary\\Build\\vcvarsall.bat`);
      assert.equal(arch, "x64"); assert.equal(inherited, environment); assert.equal(dependencies.spawn, options.spawn);
      assert.ok(calls.some(call => call.command === paths.where && call.args[0] === "cmake"));
      calls.push("vcvars"); loaded = true; return configuredEnvironment;
    },
    tarBinary: () => paths.tar,
    binaryArchitecture: path => { assert.equal(path, paths.tar); return tarArchitecture; },
    readFile: path => { assert.equal(path, paths.tar); return Buffer.from("verified tar bytes"); },
    spawn: (command, args, runOptions) => {
      calls.push({ command, args, options: runOptions });
      assert.ok(win32.isAbsolute(command));
      assert.equal(runOptions.timeout, 10_000); assert.equal(runOptions.windowsHide, true);
      assert.equal(runOptions.maxBuffer, 64 * 1024);
      const overridden = response?.(command, args, runOptions);
      if (overridden) return overridden;
      if (command === paths.where) {
        if (args[0] === "cmake") {
          assert.equal(loaded, false, "Resolve CMake before loading vcvars");
          assert.equal(runOptions.env, environment);
          return { status: 0, stdout: `${paths.cmake}\r\nC:\\other\\cmake.exe\r\n` };
        }
        if (args[0] === "vswhere.exe") return { status: 0, stdout: paths.locator };
        assert.ok(loaded); assert.equal(runOptions.env.VSLANG, "1033"); assert.equal(runOptions.env.vslang, undefined);
        return { status: 0, stdout: args[0] === "cl.exe" ? paths.compiler : paths.linker };
      }
      if (command === paths.locator) {
        assert.deepEqual(args, ["-latest", "-products", "*", "-requires", "Microsoft.VisualStudio.Component.VC.Tools.x86.x64", "-property", "installationPath"]);
        return { status: 0, stdout: `${installation}\r\n` };
      }
      if (command === paths.compiler) {
        assert.deepEqual(args, ["/Bv"]); assert.equal(runOptions.env.VSLANG, "1033");
        return { status: 2, stderr: "Microsoft (R) C/C++ Optimizing Compiler Version 19.50.35717 for x64\r\ncommand line error D8003 : missing source filename" };
      }
      if (command === paths.linker) {
        assert.deepEqual(args, ["/?"]); assert.equal(runOptions.env.VSLANG, "1033");
        return { status: 0, stdout: "Microsoft (R) Incremental Linker Version 14.50.35717.0\r\n" };
      }
      if (command === paths.cmake) {
        assert.equal(runOptions.env, environment); return { status: 0, stdout: "cmake version 4.1.2\n\nCMake suite maintained by Kitware\n" };
      }
      if (command === paths.tar) return { status: 0, stdout: "bsdtar 3.8.2 - libarchive 3.8.2 zlib/1.3.1 liblzma/5.8.1\n" };
      assert.equal(command, "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe");
      assert.deepEqual(args.slice(0, 3), ["-NoProfile", "-NonInteractive", "-EncodedCommand"]);
      const program = Buffer.from(args[3], "base64").toString("utf16le");
      assert.match(program, /CurrentBuildNumber/); assert.match(program, /\$key\.UBR/);
      assert.doesNotMatch(program, /Get-ChildItem|Set-ItemProperty|GetEnvironmentVariables/);
      return { status: 0, stdout: '{"build":"20348","ubr":"4294"}\r\n' };
    },
  };
  return { options, calls, paths, environment };
}

test("identity follows package builder selection despite a usable inherited compiler", () => {
  const f = fixture();
  const { identity, diagnostics } = collectWindowsCacheIdentity(f.options);
  assert.deepEqual(identity, {
    platform: "win32", arch: "x64", osBuild: "20348.4294", msvcToolset: "14.50.35717",
    compilerVersion: "19.50.35717", linkerVersion: "14.50.35717.0", windowsSdk: "10.0.26100.0",
    ucrtVersion: "10.0.26100.0", cmake: "4.1.2", cmakeGenerator: "NMake Makefiles",
    tarVersion: "bsdtar 3.8.2 - libarchive 3.8.2 zlib/1.3.1 liblzma/5.8.1",
    tarSha256: createHash("sha256").update("verified tar bytes").digest("hex"),
  });
  assert.equal(f.calls.filter(call => call === "vcvars").length, 1);
  assert.ok(Object.values(identity).every(value => typeof value === "string"));
  assert.ok(Object.values(diagnostics).every(value => win32.isAbsolute(value)));
  assert.equal(diagnostics.cmake, f.paths.cmake);
  assert.equal(f.environment.Path, "C:\\ambient");
  assert.doesNotMatch(JSON.stringify({ identity, diagnostics }), /never print me|PRIVATE_SECRET/);
});

test("machine-specific installation paths do not change stable identity", () => {
  const first = collectWindowsCacheIdentity(fixture().options);
  const second = collectWindowsCacheIdentity(fixture({ root: "D:\\Other Tools", installation: "D:\\VS" }).options);
  assert.deepEqual(first.identity, second.identity);
  assert.notDeepEqual(first.diagnostics, second.diagnostics);
  const changed = fixture({ configured: { VCToolsVersion: "14.51.36000" } });
  assert.notDeepEqual(first.identity, collectWindowsCacheIdentity(changed.options).identity);
  const changedTar = fixture();
  changedTar.options.readFile = () => Buffer.from("replacement tar with the same version banner");
  assert.notEqual(first.identity.tarSha256, collectWindowsCacheIdentity(changedTar.options).identity.tarSha256);
});

test("missing standard VS locator uses its first absolute ambient where result", () => {
  const f = fixture({ missingLocator: true });
  assert.equal(collectWindowsCacheIdentity(f.options).diagnostics.locator, f.paths.locator);
  assert.ok(f.calls.some(call => call.command === f.paths.where && call.args[0] === "vswhere.exe"));
});

test("CMake identity retains bounded vendor suffixes and rejects malformed version banners", () => {
  const withCmakeOutput = stdout => fixture({ response: (command, args) =>
    command.endsWith("cmake.exe") && args[0] === "--version" ? { status: 0, stdout } : null }).options;
  for (const version of ["3.31.6-msvc6", "4.1.2-rc1+vendor.2"]) {
    assert.equal(collectWindowsCacheIdentity(withCmakeOutput(`cmake version ${version}\r\n\r\nCMake suite maintained by Kitware\r\n`)).identity.cmake, version);
  }
  for (const output of ["cmake version", "cmake version 3.31.6-\nmsvc6\n", "cmake version 3.31.6-msvc6 unexpected\n",
    "cmake version 3.31.6/vendor\n", "cmake version 3.31.6-\n", `cmake version 3.31.6-${"x".repeat(128)}\n`]) {
    assert.throws(() => collectWindowsCacheIdentity(withCmakeOutput(output)), /CMake did not report its version/);
  }
});

test("MSVC linker help permits informational status only with one Microsoft version banner and no diagnostic errors", () => {
  const banner = "Microsoft (R) Incremental Linker Version 14.44.35229.0";
  const withLinker = result => fixture({ response: (command, args) =>
    command.endsWith("link.exe") && args[0] === "/?" ? result : null }).options;
  for (const status of [0, 1100]) {
    for (const stream of ["stdout", "stderr"]) {
      const result = collectWindowsCacheIdentity(withLinker({ status, [stream]: `${banner}\r\nCopyright (C) Microsoft Corporation. All rights reserved.\r\nusage: LINK [options] [files] [@commandfile]\r\n` }));
      assert.equal(result.identity.linkerVersion, "14.44.35229.0");
      assert.deepEqual(result.linkerProbe, { schema: 1, status: "validated", exitCode: status, banner, version: "14.44.35229.0" });
    }
  }
  for (const status of [1, 2, 128, 1104, 1120]) {
    assert.throws(() => collectWindowsCacheIdentity(withLinker({ status, stdout: banner })), /probe failed: link.exe/);
  }
  for (const status of [0, 1100]) {
    for (const output of ["", "link (GNU coreutils) 9.7", "Incremental Linker Version 14.44.35229.0",
      `${banner} garbage`, `${banner}\n${banner}`, `${banner}\nLINK : fatal error LNK1104: cannot open file`,
      `${banner}\nerror LNK1100: failed`, `${banner}\nLINK : error LNK1100: failed`,
      `${banner}\nfoo.obj : error LNK2001: unresolved symbol`, `${banner}\nlink.exe : fatal error LNK1100: failed`,
      `Microsoft (R) Incremental Linker Version 14.44.${"9".repeat(130)}.0`]) {
      assert.throws(() => collectWindowsCacheIdentity(withLinker({ status, stdout: output })), /Microsoft version banner|diagnostic error/);
    }
  }
  for (const commandName of ["cl.exe", "cmake.exe", "tar.exe"]) {
    const f = fixture({ response: command => command.endsWith(commandName)
      ? { status: 1100, stdout: banner } : null });
    assert.throws(() => collectWindowsCacheIdentity(f.options), /probe failed/, `${commandName} must not inherit the linker exception`);
  }
});

test("unsupported process or native machine fails before tool discovery", () => {
  for (const changes of [{ platform: "darwin" }, { processArch: "arm64" }]) {
    const f = fixture();
    assert.throws(() => collectWindowsCacheIdentity({ ...f.options, ...changes }));
    assert.equal(f.calls.length, 0);
  }
  const f = fixture({ native: "arm64" });
  assert.throws(() => collectWindowsCacheIdentity(f.options), /native x64 machine/);
  assert.deepEqual(f.calls, ["native"]);
});

test("real native architecture helper uses an absolute bounded IsWow64Process2 query", () => {
  const f = fixture();
  const ordinarySpawn = f.options.spawn;
  let queried = false;
  const spawn = (command, args, options) => {
    if (args[2] === "-EncodedCommand" && Buffer.from(args[3], "base64").toString("utf16le").includes("IsWow64Process2")) {
      assert.equal(command, "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe");
      assert.equal(options.timeout, 10_000); assert.equal(options.maxBuffer, 4096);
      assert.equal(options.env, f.environment); queried = true;
      return { status: 0, stdout: "8664\r\n" };
    }
    return ordinarySpawn(command, args, options);
  };
  // The existing loader receives this same injected spawn, just as production.
  f.options.spawn = spawn;
  assert.equal(collectWindowsCacheIdentity({ ...f.options, queryNativeArch: undefined }).identity.arch, "x64");
  assert.equal(queried, true);
});

test("tool failures and untrusted banners fail without dumping process output or environment", () => {
  for (const failure of [{ error: { code: "ETIMEDOUT" } }, { status: 1 }, { status: 0, signal: "SIGTERM" }]) {
    const f = fixture({ response: () => ({ ...failure, stdout: "secret environment", stderr: "secret environment" }) });
    assert.throws(() => collectWindowsCacheIdentity(f.options), error => /probe failed/.test(error.message) && !/secret environment/.test(error.message));
  }
  for (const response of [
    (command, args) => args[0] === "/Bv" ? { status: 2, stderr: "Compiler Version 19.50.35717 for ARM64" } : null,
    (command, args) => args[0] === "/?" ? { status: 0, stdout: "unexpected linker" } : null,
    (command, args) => command.endsWith("cmake.exe") && args[0] === "--version" ? { status: 0, stdout: "cmake version unknown" } : null,
    (command, args) => command.endsWith("tar.exe") && args[0] === "--version" ? { status: 0, stdout: "tar (GNU tar) 1.35" } : null,
  ]) assert.throws(() => collectWindowsCacheIdentity(fixture({ response }).options));
});

test("wrong MSVC target, missing SDK versions, non-native tar and relative discovery fail closed", () => {
  for (const configured of [{ VSCMD_ARG_TGT_ARCH: "arm64" }, { WindowsSDKVersion: "" }, { UCRTVersion: "" }, { VCToolsVersion: "unknown" }]) {
    assert.throws(() => collectWindowsCacheIdentity(fixture({ configured }).options));
  }
  assert.throws(() => collectWindowsCacheIdentity(fixture({ tarArchitecture: "arm64" }).options), /tar must be an x64/);
  const f = fixture({ response: (command, args) => args[0] === "cmake" ? { status: 0, stdout: "cmake.exe" } : null });
  assert.throws(() => collectWindowsCacheIdentity(f.options), /absolute Windows path/);
});

test("Windows build identity requires both build and UBR and rejects unsolicited registry data", () => {
  assert.equal(parseWindowsOsBuild('{"build":"20348","ubr":"0"}'), "20348.0");
  for (const output of ["not json", "null", "[]", '{"build":"20348"}', '{"build":"20348","ubr":""}', '{"build":"20348","ubr":"9","extra":"secret"}']) {
    assert.throws(() => parseWindowsOsBuild(output));
  }
});

test("diagnostics are optional and constrained to the exact runner temporary receipt directory", () => {
  assert.deepEqual(parseIdentityArguments([]), {});
  const env = { RUNNER_TEMP: "C:\\Runner\\_temp" };
  assert.deepEqual(parseIdentityArguments(["--diagnostics-directory", "C:\\Runner\\_temp\\electrobun-namespace-cache"], env),
    { diagnosticsDirectory: "C:\\Runner\\_temp\\electrobun-namespace-cache" });
  for (const args of [["--unknown"], ["--diagnostics-directory"], ["--diagnostics-directory", "relative"],
    ["--diagnostics-directory", "C:\\elsewhere"], ["--diagnostics-directory", "C:\\Runner\\_temp\\electrobun-namespace-cache\\.."]]) {
    assert.throws(() => parseIdentityArguments(args, env));
  }
});
