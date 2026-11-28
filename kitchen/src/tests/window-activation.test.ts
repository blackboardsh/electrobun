import { BrowserWindow, BuildConfig } from "electrobun/main";
import { mkdtemp, mkdir, writeFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { defineTest, expect, sleep } from "../test-framework/types";

// A separate native app owns foreground focus. Querying NSWorkspace requires
// neither Accessibility nor Apple Events permission and avoids using a user's app.
const probeSource = `
#import <AppKit/AppKit.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
int main(int argc, const char **argv) {
  @autoreleasepool {
    if (argc > 1 && strcmp(argv[1], "frontmost") == 0) {
      printf("%d\\n", NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier);
      return 0;
    }
    if (argc > 2 && strcmp(argv[1], "activate") == 0) {
      NSRunningApplication *target = [NSRunningApplication runningApplicationWithProcessIdentifier:atoi(argv[2])];
      return [target activateWithOptions:0] ? 0 : 1;
    }
    NSApplication *app = NSApplication.sharedApplication;
    [app setActivationPolicy:NSApplicationActivationPolicyRegular];
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(20, 20, 220, 100)
        styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    window.title = @"Electrobun activation test companion";
    [app finishLaunching];
    [window makeKeyAndOrderFront:nil];
    [app activateIgnoringOtherApps:YES];
    [app run];
  }
  return 0;
}
`;

export const windowActivationTests = [defineTest({
  name: "macOS launch activation preserves external foreground application",
  category: "BrowserWindow",
  description: "A separate native companion keeps focus when runtime.activateOnLaunch is false; explicit activation still works",
  requires: { platform: "darwin" },
  automatedFirst: true,
  timeout: 30000,
  async run({ log }) {
    const root = await mkdtemp(join(tmpdir(), "electrobun-activation-"));
    const bundle = join(root, "Activation Probe.app");
    const binary = join(bundle, "Contents", "MacOS", "probe");
    const windows: BrowserWindow[] = [];
    const config = BuildConfig.getSync();
    const priorRuntime = config.runtime;
    let companion: ReturnType<typeof Bun.spawn> | undefined;
    async function run(argv: string[]) {
      const child = Bun.spawn(argv, { stdout: "pipe", stderr: "pipe" });
      const [stdout, stderr, code] = await Promise.all([
        new Response(child.stdout).text(), new Response(child.stderr).text(), child.exited,
      ]);
      if (code !== 0) throw new Error(`Activation probe failed (${code}): ${stderr}`);
      return stdout.trim();
    }
    const frontmost = async () => Number(await run([binary, "frontmost"]));
    async function waitForForeground(pid: number) {
      const deadline = Date.now() + 5000;
      let current = 0;
      do {
        current = await frontmost();
        if (current === pid) return;
        await sleep(50);
      } while (Date.now() < deadline);
      throw new Error(`Expected foreground PID ${pid}, observed ${current}`);
    }
    async function assertStillForeground(pid: number) {
      // Observe across native creation, page loading, and deferred UI turns.
      const deadline = Date.now() + 750;
      do {
        expect(await frontmost()).toBe(pid);
        await sleep(50);
      } while (Date.now() < deadline);
    }
    const create = (activate?: boolean) => {
      const window = new BrowserWindow({
        renderer: "native", title: "Activation regression", html: "<p>Window activation regression</p>",
        frame: { x: 260, y: 20, width: 240, height: 150 },
        ...(activate === undefined ? {} : { activate }),
      });
      windows.push(window);
      return window;
    };
    try {
      await mkdir(join(bundle, "Contents", "MacOS"), { recursive: true });
      const source = join(root, "probe.m");
      await writeFile(source, probeSource);
      await writeFile(join(bundle, "Contents", "Info.plist"), `<?xml version="1.0"?><plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>sh.blackboard.electrobun-activation-probe</string>
        <key>CFBundleExecutable</key><string>probe</string><key>CFBundlePackageType</key><string>APPL</string>
        <key>CFBundleName</key><string>Activation Probe</string></dict></plist>`);
      await run(["/usr/bin/xcrun", "clang", "-fobjc-arc", "-framework", "AppKit", source, "-o", binary]);
      companion = Bun.spawn([binary], { stdout: "ignore", stderr: "ignore" });
      await waitForForeground(companion.pid);
      config.runtime = { ...priorRuntime, activateOnLaunch: false };
      create();
      await assertStillForeground(companion.pid);
      create(false);
      await assertStillForeground(companion.pid);
      const active = create(true);
      await waitForForeground(process.pid);
      await run([binary, "activate", String(companion.pid)]);
      await waitForForeground(companion.pid);
      active.show();
      await waitForForeground(process.pid);
      log("Native companion retained foreground across default/explicit inactive windows; explicit activate and show restored app focus");
    } finally {
      if (priorRuntime === undefined) delete config.runtime;
      else config.runtime = priorRuntime;
      for (const window of windows) window.close();
      if (companion) {
        companion.kill();
        await companion.exited;
      }
      await rm(root, { recursive: true, force: true });
    }
  },
})];
