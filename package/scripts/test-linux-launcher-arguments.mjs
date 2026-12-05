import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

if (process.platform !== "linux") {
  console.log("Linux launcher arguments: skipped on non-Linux host");
  process.exit(0);
}
const packageRoot = fileURLToPath(new URL("../", import.meta.url));
const source = join(packageRoot, "src/launcher");
const directory = mkdtempSync(join(tmpdir(), "electrobun-launcher-arguments-"));
function run(command, args, options = {}) {
  const result = spawnSync(command, args, { stdio: "inherit", timeout: 180_000, ...options });
  if (result.error) throw result.error;
  if (result.status !== 0) throw new Error(`${command} failed: ${result.status ?? result.signal}`);
}
try {
  // Cold ARM compilation can exceed the runtime test budget. Bound fixture
  // preparation separately; the integration process keeps its 180-second limit.
  run(join(packageRoot, "vendors/zig/zig"), ["build", "-Doptimize=ReleaseFast", "--prefix", directory], { cwd: source, timeout: 300_000 });
  run(process.execPath, ["--test", join(source, "arguments.integration.test.mjs")], {
    env: { ...process.env, ELECTROBUN_TEST_LAUNCHER: join(directory, "bin/launcher") },
  });
} finally {
  rmSync(directory, { recursive: true, force: true });
}
