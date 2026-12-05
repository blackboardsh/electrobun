import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { resolve, win32 } from "node:path";
import { fileURLToPath } from "node:url";
import { loadMsvcEnvironment, mergeWindowsEnvironment } from "../../../package/scripts/windows-msvc-environment.mjs";
import { systemTarBinary } from "../../../package/scripts/windows-tar.mjs";
import { nativeWindowsArchitecture } from "../../../package/scripts/zig-compiler-host.mjs";
import { windowsBinaryArchitecture } from "../../../package/scripts/windows-binary-architecture.mjs";

const value = (env, name) => env[Object.keys(env).find(key => key.toLowerCase() === name.toLowerCase())] ?? "";
const osBuildProgram = String.raw`$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$key = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
@{ build = [string]$key.CurrentBuildNumber; ubr = [string]$key.UBR } | ConvertTo-Json -Compress
`;

function absolutePath(path, label) {
  assert.ok(typeof path === "string" && win32.isAbsolute(path) && win32.parse(path).root.length > 1 &&
    !/[\r\n\0]/u.test(path), `${label} must be an absolute Windows path`);
  return path;
}

function numericVersion(version, label) {
  const normalized = String(version ?? "").replace(/[\\/]+$/u, "");
  assert.match(normalized, /^\d+(?:\.\d+){1,3}$/u, `${label} must be a complete numeric version`);
  return normalized;
}

export function parseWindowsOsBuild(output) {
  let data;
  try { data = JSON.parse(output); } catch { throw new Error("Windows build query did not return JSON"); }
  assert.ok(data && !Array.isArray(data) && typeof data === "object" &&
    Object.keys(data).length === 2 && /^\d+$/u.test(data.build) && /^\d+$/u.test(data.ubr),
  "Windows build query must return build and UBR");
  return `${data.build}.${data.ubr}`;
}

// All discovery is read-only. Paths go into a separate diagnostic receipt;
// only installed versions and the selected tar bytes identify reusable builds.
export function collectWindowsCacheIdentity({
  platform = process.platform, processArch = process.arch, env = process.env,
  spawn = spawnSync, exists = existsSync, loadMsvc = loadMsvcEnvironment,
  queryNativeArch = nativeWindowsArchitecture, tarBinary = systemTarBinary,
  binaryArchitecture = windowsBinaryArchitecture, readFile = readFileSync,
} = {}) {
  assert.equal(platform, "win32", "Windows cache identity requires Windows");
  assert.equal(processArch, "x64", "Windows cache identity requires an x64 Node process");
  const systemRoot = absolutePath(value(env, "SystemRoot"), "SystemRoot");
  const where = win32.join(systemRoot, "System32", "where.exe");
  const powershell = win32.join(systemRoot, "System32", "WindowsPowerShell", "v1.0", "powershell.exe");
  const run = (command, args, environment = env, allowedStatuses = [0]) => {
    absolutePath(command, "Probe executable");
    const result = spawn(command, args, {
      env: environment, encoding: "utf8", windowsHide: true, timeout: 10_000, maxBuffer: 64 * 1024,
    });
    assert.ok(!result.error && !result.signal && allowedStatuses.includes(result.status),
      `Windows cache identity probe failed: ${win32.basename(command)}${command === where ? ` ${args[0]}` : ""} (${result.error?.code || result.signal || result.status})`);
    return result;
  };
  const native = queryNativeArch({ env, run: (command, args, options) => {
    absolutePath(command, "Native architecture probe");
    return spawn(command, args, { ...options, env, timeout: 10_000 });
  } });
  assert.equal(native, "x64", "Windows cache identity requires a native x64 machine");
  const find = (name, environment = env) => {
    const found = String(run(where, [name], environment).stdout || "").split(/\r?\n/, 1)[0].trim();
    absolutePath(found, `${name} selection`);
    assert.ok(exists(found), `${name} selection does not exist`);
    return found;
  };

  // build.ts stores the first ambient `where.exe cmake` result before its
  // build commands call vcvarsall. Do not substitute VS's bundled CMake.
  const cmake = find("cmake");
  const standardLocator = win32.join(value(env, "ProgramFiles(x86)") || "C:\\Program Files (x86)",
    "Microsoft Visual Studio", "Installer", "vswhere.exe");
  const locator = exists(standardLocator) ? absolutePath(standardLocator, "VS locator") : find("vswhere.exe");
  const installation = String(run(locator, ["-latest", "-products", "*", "-requires",
    "Microsoft.VisualStudio.Component.VC.Tools.x86.x64", "-property", "installationPath"]).stdout || "").trim();
  absolutePath(installation, "Visual Studio installation");
  const vcvars = win32.join(installation, "VC", "Auxiliary", "Build", "vcvarsall.bat");
  assert.ok(exists(vcvars), "Selected Visual Studio vcvarsall.bat does not exist");
  if (value(env, "ComSpec")) absolutePath(value(env, "ComSpec"), "ComSpec");
  // Deliberately bypass msvcEnvironment's ambient-compiler fast path: the
  // package builder always selects the latest matching VS installation.
  const configured = loadMsvc(vcvars, "x64", env, { spawn });
  assert.equal(value(configured, "VSCMD_ARG_TGT_ARCH").toLowerCase(), "x64", "MSVC setup selected the wrong target");
  assert.ok(value(configured, "INCLUDE") && value(configured, "LIB"), "MSVC setup did not supply SDK include/library paths");
  const localized = mergeWindowsEnvironment(configured, { VSLANG: "1033" });
  const compiler = find("cl.exe", localized);
  const linker = find("link.exe", localized);
  const compilerResult = run(compiler, ["/Bv"], localized, [0, 2]);
  const compilerBanner = `${compilerResult.stdout || ""}\n${compilerResult.stderr || ""}`;
  const compilerMatch = compilerBanner.match(/Compiler Version (\d+(?:\.\d+){1,3}) for (x64|ARM64)\b/iu);
  assert.equal(compilerMatch?.[2].toLowerCase(), "x64", "Selected compiler must identify the x64 target");
  // MSVC's informational help exits 1100; this exception applies only to
  // this help query, and still requires one Microsoft banner without errors.
  // https://dart.googlesource.com/native.git/+/9d35138f/pkgs/native_toolchain_c/lib/src/native_toolchain/msvc.dart
  const linkerResult = run(linker, ["/?"], localized, [0, 1100]);
  const linkerOutput = `${linkerResult.stdout || ""}\n${linkerResult.stderr || ""}`;
  assert.ok(!/(?:\b(?:fatal\s+)?error\s+LNK\d+\b|^\s*(?:LINK\s*:\s*)?(?:fatal\s+)?error\b)/imu.test(linkerOutput),
    "Selected linker help reported a diagnostic error");
  const linkerMatches = [...linkerOutput.matchAll(/^Microsoft \(R\) Incremental Linker Version (\d+(?:\.\d+){1,3})[ \t]*\r?$/gmu)];
  assert.ok(linkerMatches.length === 1 && linkerMatches[0][0].trim().length <= 128,
    "Selected linker did not report exactly one bounded Microsoft version banner");
  const linkerVersion = linkerMatches[0][1];
  const linkerProbe = { schema: 1, status: "validated", exitCode: linkerResult.status,
    banner: linkerMatches[0][0].trim(), version: linkerVersion };
  const cmakeResult = run(cmake, ["--version"]);
  // Visual Studio ships versions such as 3.31.6-msvc6. Preserve that vendor
  // identity rather than treating its build as the upstream numeric release.
  const cmakeMatch = String(cmakeResult.stdout || "")
    .match(/^cmake version (\d+(?:\.\d+){1,3}(?:[-+][A-Za-z0-9][A-Za-z0-9.+-]*)?)(?:\r?\n|$)/u);
  assert.ok(cmakeMatch && cmakeMatch[1].length <= 128, "Selected CMake did not report its version");
  const osBuild = parseWindowsOsBuild(String(run(powershell, ["-NoProfile", "-NonInteractive", "-EncodedCommand",
    Buffer.from(osBuildProgram, "utf16le").toString("base64")]).stdout || ""));
  const tar = absolutePath(tarBinary(), "Native tar");
  assert.equal(binaryArchitecture(tar), "x64", "Native tar must be an x64 Windows executable");
  const tarResult = run(tar, ["--version"]);
  const tarVersion = String(tarResult.stdout || "").trim();
  assert.ok(/^bsdtar \d+(?:\.\d+){1,3}\b/u.test(tarVersion) && !/[\r\n\0]/u.test(tarVersion),
    "Native tar must report a single bsdtar version line");
  const identity = {
    platform: "win32", arch: "x64", osBuild,
    msvcToolset: numericVersion(value(configured, "VCToolsVersion"), "MSVC toolset"),
    compilerVersion: numericVersion(compilerMatch[1], "Compiler"),
    linkerVersion: numericVersion(linkerVersion, "Linker"),
    windowsSdk: numericVersion(value(configured, "WindowsSDKVersion"), "Windows SDK"),
    ucrtVersion: numericVersion(value(configured, "UCRTVersion"), "UCRT"),
    cmake: cmakeMatch[1], cmakeGenerator: "NMake Makefiles",
    tarVersion, tarSha256: createHash("sha256").update(readFile(tar)).digest("hex"),
  };
  return { identity, diagnostics: { where, powershell, locator, installation, vcvars, compiler, linker, cmake, tar }, linkerProbe };
}

export function parseIdentityArguments(args, env = process.env) {
  if (args.length === 0) return {};
  assert.ok(args.length === 2 && args[0] === "--diagnostics-directory", "Usage: windows-cache-identity.mjs [--diagnostics-directory directory]");
  const temporary = absolutePath(value(env, "RUNNER_TEMP"), "RUNNER_TEMP");
  const directory = absolutePath(args[1], "Diagnostics directory");
  assert.equal(win32.resolve(directory).toLowerCase(), win32.join(temporary, "electrobun-namespace-cache").toLowerCase(),
    "Diagnostics must use RUNNER_TEMP/electrobun-namespace-cache");
  return { diagnosticsDirectory: directory };
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const options = parseIdentityArguments(process.argv.slice(2));
  const { identity, diagnostics, linkerProbe } = collectWindowsCacheIdentity();
  if (options.diagnosticsDirectory) {
    mkdirSync(options.diagnosticsDirectory, { recursive: true });
    writeFileSync(win32.join(options.diagnosticsDirectory, "windows-tool-paths.json"), `${JSON.stringify(diagnostics, null, 2)}\n`);
    writeFileSync(win32.join(options.diagnosticsDirectory, "windows-linker-probe.json"), `${JSON.stringify(linkerProbe, null, 2)}\n`);
  }
  process.stdout.write(`${JSON.stringify(identity)}\n`);
}
