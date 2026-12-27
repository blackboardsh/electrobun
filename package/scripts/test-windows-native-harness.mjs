import { spawnSync } from "node:child_process";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { BUN_VERSION } from "../src/shared/bun-version.ts";
import { selectHutchBinary } from "./hutch-launcher.mjs";
import { parseHutchPragma } from "./verify-release-toolchain.mjs";

const packageRoot = dirname(dirname(fileURLToPath(import.meta.url)));
const hutchVersion = parseHutchPragma(readFileSync(join(packageRoot, "hutch.config.ts"), "utf8")).hutch;
export const nativeHarnessTests = [
  "src/shared/native-cpp-harness.test.ts",
  "src/shared/cef-response-filter.test.ts",
  "src/shared/menu-commands.test.ts",
  "src/shared/ui-ime.test.ts",
  "src/shared/windows-save-as.test.ts",
  "src/shared/windows-secret.test.ts",
  "src/shared/windows-power.test.ts",
  "src/shared/windows-tray.test.ts",
];

// Keep this diagnostic independent of the devkit, package installation, and
// SDK caches: native tests discover the runner's installed MSVC themselves.
export function runWindowsNativeHarness({
  expectedArch = process.env.EXPECTED_ARCH,
  platform = process.platform,
  arch = process.arch,
  environment = process.env,
  spawn = spawnSync,
  record = () => {},
} = {}) {
  if (platform !== "win32" || !["x64", "arm64"].includes(expectedArch) || arch !== expectedArch) {
    throw new Error(`Expected native Windows ${expectedArch} Node, got ${platform} ${arch}`);
  }
  const env = { ...environment, HUTCH_RUNTIME: "bun", HUTCH_NO_UPDATE_CHECK: "1" };
  const hutch = selectHutchBinary(env);
  const run = (name, command, args, timeout) => {
    const result = spawn(command, args, {
      cwd: packageRoot, env, encoding: "utf8", windowsHide: true,
      timeout, maxBuffer: 16 * 1024 * 1024,
    });
    record(name, `${result.stdout ?? ""}${result.stderr ?? ""}${result.error ? `\n${result.error.message}\n` : ""}`);
    if (result.error || result.status !== 0) {
      throw new Error(`${name} failed (${result.error?.code ?? result.signal ?? result.status ?? "unknown"})`);
    }
    return String(result.stdout ?? "").trim();
  };

  const selectedHutch = run("hutch-version", hutch, ["--version"], 180_000);
  if (selectedHutch !== hutchVersion) throw new Error(`Expected Hutch ${hutchVersion}, got ${selectedHutch}`);
  const identity = JSON.parse(run("bun-identity", hutch, ["-p",
    "JSON.stringify({platform:process.platform,arch:process.arch,bun:process.versions.bun,cottontail:process.versions.cottontail})",
  ], 180_000));
  if (identity.platform !== "win32" || identity.arch !== expectedArch
    || identity.bun !== BUN_VERSION || identity.cottontail !== undefined) {
    throw new Error(`Expected native Windows ${expectedArch} Bun ${BUN_VERSION}, got ${JSON.stringify(identity)}`);
  }
  // Use the same pinned Bun selection as the full unit suite. The tests verify
  // the emitted PE architecture before running each native executable.
  run("native-cpp-tests", process.execPath,
    ["scripts/run-bun-test.js", ...nativeHarnessTests], 600_000);
}

if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href === import.meta.url) {
  const outputDirectory = resolve(process.env.ELECTROBUN_NATIVE_HARNESS_LOG_DIR || join(packageRoot, "artifacts", "native-harness"));
  mkdirSync(outputDirectory, { recursive: true });
  try {
    runWindowsNativeHarness({ record(name, output) {
      writeFileSync(join(outputDirectory, `${name}.log`), output);
      process.stdout.write(output);
    } });
    writeFileSync(join(outputDirectory, "result.json"), JSON.stringify({ status: "passed", arch: process.arch }) + "\n");
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    writeFileSync(join(outputDirectory, "result.json"), JSON.stringify({ status: "failed", arch: process.arch, error: message }) + "\n");
    console.error(message);
    process.exitCode = 1;
  }
}
