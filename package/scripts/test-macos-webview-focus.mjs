import { execFileSync } from "node:child_process";
import { copyFileSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

if (process.platform !== "darwin") {
  console.log("SKIP: WebKit responder transfers require macOS");
  process.exit(0);
}

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const devkit = process.env.HUTCH_ELECTROBUN_DEVKIT_ROOT ?? join(root, "dist");
const scratch = mkdtempSync(join(tmpdir(), "electrobun-webview-focus-"));
try {
  // The production wrapper loads its dependencies relative to @executable_path.
  for (const name of ["libNativeWrapper.dylib", "libasar.dylib"]) {
    copyFileSync(join(devkit, name), join(scratch, name));
  }
  const binary = join(scratch, "focus");
  execFileSync("xcrun", ["clang++", "-std=c++20", "-fobjc-arc", "-framework", "Cocoa",
    "-framework", "WebKit", join(root, "src/native/macos/webview_focus.test.mm"),
    join(scratch, "libNativeWrapper.dylib"), "-o", binary], { stdio: "inherit", timeout: 120_000 });
  execFileSync(binary, [], { cwd: scratch, stdio: "inherit", timeout: 45_000 });
} finally {
  rmSync(scratch, { recursive: true, force: true });
}
