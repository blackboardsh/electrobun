import { spawnSync } from "node:child_process";
import { dirname, join } from "node:path";
import { msvcEnvironment } from "./windows-msvc-environment.mjs";
import { assertWindowsBinaryArchitecture } from "./windows-binary-architecture.mjs";

// Match the Windows native wrapper's compiler instead of building Zig's
// MinGW C++ runtime from a cold cache inside each bounded unit test.
/**
 * @param {{ root: string, source: string, executable: string, platform?: NodeJS.Platform,
 *   arch?: string, env?: NodeJS.ProcessEnv }} paths
 * @param {{ spawn?: (command: string, args: string[], options: import("node:child_process").SpawnSyncOptionsWithStringEncoding & { env: NodeJS.ProcessEnv }) =>
 *   { status?: number | null, stdout?: string, stderr?: string, error?: NodeJS.ErrnoException } }} [dependencies]
 */
export function compileNativeCppHarness({ root, source, executable,
  platform = process.platform, arch = process.arch, env = process.env },
  { spawn = spawnSync } = {}) {
  let command, args, compilerEnvironment = env;
  if (platform === "win32") {
    compilerEnvironment = msvcEnvironment({ arch, env, spawn });
    command = "cl.exe";
    args = ["/nologo", "/std:c++17", "/EHsc", "/O2", "/MT", "/utf-8", "/DNOMINMAX",
      source, `/Fo${join(dirname(executable), "native-harness.obj")}`, `/Fe${executable}`];
  } else {
    command = env.ZIG_BINARY || join(root, "vendors/zig/zig");
    args = ["c++", "-std=c++17", "-O2", source, "-o", executable];
  }
  const result = spawn(command, args, { ...(platform === "win32" ? { cwd: dirname(executable) } : {}), env: compilerEnvironment,
    encoding: "utf8", windowsHide: true, timeout: platform === "win32" ? 180_000 : 120_000 });
  if (result.error) throw new Error(`Native C++ harness compilation failed (${result.error.code ?? result.error.message})`, { cause: result.error });
  if (result.status !== 0) {
    throw new Error(`Native C++ harness compilation exited with ${result.status ?? "unknown"}\n${result.stdout || ""}\n${result.stderr || ""}`);
  }
  if (platform === "win32") assertWindowsBinaryArchitecture(executable, arch);
}
