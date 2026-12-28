import { spawnSync } from "node:child_process";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

// These fixtures compile the same production helpers used by the native
// wrapper and exercise AppKit/WebKit directly. Keep them sequential: several
// tests depend on application focus, native menus, or the shared pasteboard.
const packageDir = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const fixtures = [
  "test-macos-window-display-readiness.sh",
  "test-macos-pending-resize.sh",
  "test-macos-url-open.sh",
  "test-macos-text-drag.sh",
  "test-macos-frame-policy.sh",
  "test-macos-webview-policy.sh",
  "test-macos-webview-downloads.sh",
  "test-macos-inspector-layout.sh",
  "test-macos-spell-check.sh",
  "test-macos-cookies.sh",
  "test-macos-session-network.sh",
  "test-macos-shortcuts.sh",
  "test-macos-shortcut-delivery.sh",
  "test-macos-screen-startup.sh",
  "test-macos-menu-dock.mjs",
  "test-macos-tray.sh",
  "test-macos-window-input.mjs",
  "test-macos-window-geometry.mjs",
  "test-macos-notifications.sh",
  "test-macos-login-item.sh",
  "test-macos-system-appearance.sh",
  "test-macos-power.sh",
  "test-macos-clipboard.sh",
  "test-macos-secret.sh",
  "test-macos-webview-output.sh",
  "test-macos-native-image.sh",
  "macos-release-symbols.test.mjs",
  "test-macos-save-as.sh",
  "test-macos-overlay-clipping.mjs",
];

if (process.platform !== "darwin") {
  console.log("SKIP: macOS native regressions require Darwin");
} else {
  const failures = [];
  for (const fixture of fixtures) {
    console.log(`\n[macos-native] ${fixture}`);
    const result = spawnSync(fixture.endsWith(".sh") ? "/bin/bash" : process.execPath,
      [resolve(packageDir, "scripts", fixture)], {
        cwd: packageDir, stdio: "inherit", timeout: 180_000,
      });
    if (result.error || result.status !== 0) {
      failures.push(fixture);
      console.error(`[macos-native] ${fixture} failed: ${result.error?.message ?? result.signal ?? result.status}`);
    }
  }
  console.log(`[macos-native] ${fixtures.length - failures.length}/${fixtures.length} fixtures passed`);
  if (failures.length) {
    console.error(`Failed fixtures: ${failures.join(", ")}`);
    process.exitCode = 1;
  }
}
