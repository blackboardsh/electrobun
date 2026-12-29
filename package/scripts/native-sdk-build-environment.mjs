// Only the CI harnesses offer the compilers already staged by package/build.ts
// to Hutch's normal resolver. Zig needs Hutch's own patched distribution.
import { spawnSync } from "node:child_process";
import { readFileSync, realpathSync } from "node:fs";
import { dirname, isAbsolute, join, posix, resolve, win32 } from "node:path";
import { fileURLToPath } from "node:url";
import { selectHutchBinary } from "./hutch-launcher.mjs";
import { validateDesktopCacheRoots } from "./namespace-build-cache.mjs";
import { NATIVE_DEVKIT_MANIFEST_FILENAME, validateNativeDevkitManifest } from "./validate-native-devkit.mjs";
import { GO_VERSION } from "../src/shared/go-version.ts";
import { RUST_VERSION } from "../src/shared/rust-version.ts";
import { rustHostTriple, verifyGoToolchain, verifyRustToolchain } from "../src/shared/vendored-toolchain-host.ts";
import { assertMachOArchitecture, inspectMachODeploymentTargets } from "./verify-macho-deployment-target.js";
import { assertWindowsBinaryArchitecture } from "./windows-binary-architecture.mjs";

const packageRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const kitchenRoot = resolve(packageRoot, "..", "kitchen");

export function nativeSdkBuildEnvironment(environment, devkit, options) {
  const { platform, arch } = devkit;
  const supportedHost = platform === "win32" ? arch === "arm64" : platform === "darwin" && arch === "x64";
  return supportedHost ? compilerEnvironment(environment, devkit, options) : environment;
}

export function kitchenBuildEnvironment(environment, { platform = process.platform, arch = process.arch, ...options } = {}) {
  if (platform !== "win32" || arch !== "x64") return environment;
  return compilerEnvironment(environment, { platform, arch }, options);
}

function compilerEnvironment(environment, { platform, arch, manifest }, { root = packageRoot, run = spawnSync } = {}) {
  const sdk = environment.ELECTROBUN_KITCHEN_MAIN_PROCESS;
  const windows = platform === "win32";
  const paths = windows ? win32 : posix;
  if (environment.GITHUB_ACTIONS !== "true" ||
    environment.ELECTROBUN_BUILD_ARCH !== arch || !["rust", "go"].includes(sdk) ||
    !paths.isAbsolute(selectHutchBinary(environment))) return environment;

  const keys = Object.keys(environment);
  const keyName = key => windows ? key.toUpperCase() : key;
  const pathKeys = keys.filter(key => keyName(key) === "PATH");
  const override = sdk === "rust" ? /^(?:ELECTROBUN_)?(?:RUSTC|CARGO)$/ : /^ELECTROBUN_GO$/;
  if (keys.some(key => override.test(keyName(key))) || pathKeys.length !== 1 || !environment[pathKeys[0]]) return environment;
  const version = sdk === "rust" ? RUST_VERSION : GO_VERSION;
  const host = { os: windows ? "win" : "macos", arch };
  try {
    const rootPath = realpathSync(root);
    let vendors = join(rootPath, "vendors");
    // A Kitchen build runs after package/build.ts. Only offer this checkout's
    // compilers when Hutch is using its freshly staged, matching devkit.
    if (windows && arch === "x64") {
      const dist = join(rootPath, "dist");
      const devkit = environment.HUTCH_ELECTROBUN_DEVKIT_ROOT;
      const manifestPath = join(dist, NATIVE_DEVKIT_MANIFEST_FILENAME);
      if (!devkit || !isAbsolute(devkit) || realpathSync(devkit) !== dist || realpathSync(manifestPath) !== manifestPath) return environment;
      manifest = validateNativeDevkitManifest({
        coreRoot: dist, expectedTarget: host,
        expectedVersion: JSON.parse(readFileSync(join(rootPath, "package.json"), "utf8")).version,
      });
      // Namespace mounts package/vendors through a junction. Resolve only
      // that mount, never nested redirects to other compiler installations.
      if (environment.ELECTROBUN_NAMESPACE_BUILD_CACHE === "1") {
        vendors = validateDesktopCacheRoots([{ name: "vendors", path: vendors }], environment.NSC_CACHE_PATH)[0].resolvedPath;
      }
    }
    if (manifest.toolchains[sdk].defaultVersion !== version) return environment;
    const directory = join(vendors, sdk);
    const bin = join(directory, "bin");
    const stamp = join(directory, `.${sdk}-version`);
    if (bin.includes(paths.delimiter) || realpathSync(stamp) !== stamp || readFileSync(stamp, "utf8").trim() !== version) return environment;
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
