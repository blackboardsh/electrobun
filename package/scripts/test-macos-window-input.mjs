import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";

if (process.platform !== "darwin") {
  console.log("SKIP: macOS window input requires AppKit");
  process.exit(0);
}
const root = resolve(fileURLToPath(new URL("..", import.meta.url)));
const temporary = mkdtempSync(join(tmpdir(), "electrobun-window-input-"));
try {
  const contents = join(temporary, "WindowInput.app", "Contents");
  mkdirSync(join(contents, "MacOS"), { recursive: true });
  writeFileSync(join(contents, "Info.plist"), `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.electrobun.tests.window-input</string>
<key>CFBundleExecutable</key><string>window-input</string>
<key>CFBundleName</key><string>Window Input Regression</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>`);
  const executable = join(contents, "MacOS", "window-input");
  const compiled = spawnSync("xcrun", ["clang++", "-std=c++20", "-fobjc-arc", "-fblocks",
    "-framework", "Cocoa", "-framework", "WebKit", "-framework", "QuartzCore",
    join(root, "src/native/macos/window_input.test.mm"), "-o", executable],
    { stdio: "inherit", timeout: 120_000 });
  if (compiled.error) throw compiled.error;
  if (compiled.status !== 0) process.exitCode = compiled.status ?? 1;
  else {
    const tested = spawnSync(executable, [], { stdio: "inherit", timeout: 60_000 });
    if (tested.error) throw tested.error;
    process.exitCode = tested.status ?? 1;
  }
} finally {
  rmSync(temporary, { recursive: true, force: true });
}
