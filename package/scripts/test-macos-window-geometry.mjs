import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

if (process.platform !== "darwin") {
  console.log("SKIP: macOS window geometry test requires Darwin");
  process.exit(0);
}

const packageDir = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const temporary = mkdtempSync(join(tmpdir(), "electrobun-window-geometry-"));
const binary = join(temporary, "window-geometry-test");
function run(command, args, timeout) {
  const result = spawnSync(command, args, { stdio: "inherit", timeout });
  if (result.error) throw result.error;
  if (result.status !== 0) throw new Error(`${command} failed: ${result.status ?? result.signal}`);
}
try {
  run("xcrun", ["clang++", "-std=c++20", "-fobjc-arc", "-fblocks",
    "-framework", "Cocoa", "-framework", "WebKit", "-framework", "Metal",
    "-framework", "QuartzCore",
    join(packageDir, "src/native/macos/window_geometry.test.mm"), "-o", binary], 120_000);
  run(binary, [], 45_000);
} finally {
  rmSync(temporary, { recursive: true, force: true });
}
