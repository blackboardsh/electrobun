import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

if (process.platform !== "linux") {
  console.log("Linux WebKit partition tests: skipped on non-Linux host");
  process.exit(0);
}
if (!process.env.DISPLAY) throw new Error("Linux WebKit partition tests require DISPLAY");
function run(command, args, options = {}) {
  const result = spawnSync(command, args, { timeout: 120_000, ...options });
  if (result.error) throw result.error;
  if (result.status !== 0) throw new Error(`${command} failed: ${result.status ?? result.signal}`);
  return result;
}
const directory = mkdtempSync(join(tmpdir(), "electrobun-webkit-partitions-"));
try {
  const flags = run("pkg-config", ["--cflags", "--libs", "webkit2gtk-4.1"], {
    encoding: "utf8", stdio: ["ignore", "pipe", "inherit"],
  }).stdout.trim().split(/\s+/);
  // The Linux notification wrapper uses the same JavaScriptCore and GIO
  // headers. Its fixture starts a private bus before loading the controller.
  const notifications = join(directory, "notifications");
  run(process.env.CXX ?? "c++", ["-std=c++17", "-Wall", "-Wextra", "-Werror",
    fileURLToPath(new URL("../src/native/linux/tests/notifications_test.cpp", import.meta.url)),
    "-o", notifications, ...flags], { stdio: "inherit" });
  run(notifications, [], { stdio: "inherit", timeout: 15_000 });
  const binary = join(directory, "partitions");
  run(process.env.CXX ?? "c++", ["-std=c++17", "-Wall", "-Wextra", "-Werror",
    fileURLToPath(new URL("../src/native/linux/tests/webkit_partition_context_test.cpp", import.meta.url)),
    "-o", binary, ...flags], { stdio: "inherit" });
  for (const setting of ["enabled", "disabled"]) {
    for (const partition of ["persistent", "ephemeral"]) {
      run(binary, [setting, partition], {
        stdio: "inherit", timeout: 30_000,
        // This context/sandbox fixture does not exercise accessibility. Hosted
        // Xvfb sessions need not provide org.a11y.Bus; keep genuine GTK warnings
        // fatal without allowing the optional AT-SPI bridge to abort startup.
        env: { ...process.env, GDK_BACKEND: "x11", G_DEBUG: "fatal-warnings", NO_AT_BRIDGE: "1",
          XDG_DATA_HOME: join(directory, "data"), XDG_CACHE_HOME: join(directory, "cache") },
      });
      console.log(`PASS ${setting} sandbox / ${partition} partition`);
    }
  }
  for (const fixture of ["webkit_mask_region", "webkit_mask"]) {
    const test = join(directory, fixture);
    run(process.env.CXX ?? "c++", ["-std=c++17", "-Wall", "-Wextra", "-Werror",
      fileURLToPath(new URL(`../src/native/linux/tests/${fixture}_test.cpp`, import.meta.url)),
      "-o", test, ...flags, "-lX11"], { stdio: "inherit" });
    run(test, [], {
      stdio: "inherit", timeout: 30_000,
      env: { ...process.env, GDK_BACKEND: "x11", NO_AT_BRIDGE: "1", G_DEBUG: "fatal-warnings",
        XDG_DATA_HOME: join(directory, "data"), XDG_CACHE_HOME: join(directory, "cache") },
    });
    console.log(`PASS ${fixture}`);
  }
} finally {
  rmSync(directory, { recursive: true, force: true });
}
