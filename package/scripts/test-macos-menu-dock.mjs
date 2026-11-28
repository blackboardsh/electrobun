#!/usr/bin/env node
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";

if (process.platform !== "darwin") {
  console.log("SKIP: macOS menu and Dock tests require AppKit");
  process.exit(0);
}
const packageDir = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const temp = mkdtempSync(join(tmpdir(), "electrobun-menu-dock-"));
const binary = join(temp, "menu-dock-test");
try {
  for (const [command, args] of [
    ["xcrun", ["--sdk", "macosx", "clang++", "-std=c++20", "-fobjc-arc", "-fblocks", "-framework", "AppKit",
      join(packageDir, "src/native/macos/menu_dock.test.mm"), "-o", binary]],
    [binary, []],
  ]) {
    const result = spawnSync(command, args, { stdio: "inherit", timeout: 120_000 });
    if (result.error) throw result.error;
    if (result.status !== 0) throw new Error(`${command} failed: ${result.status ?? result.signal}`);
  }
} finally {
  rmSync(temp, { recursive: true, force: true });
}
