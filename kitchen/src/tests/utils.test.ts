// Utils Tests - Tests for utility functions (clipboard, notifications, etc.)

import { defineTest, expect, sleep } from "../test-framework/types";
import { Utils } from "electrobun/main";
import { mkdir, mkdtemp, writeFile, access } from "fs/promises";
import { homedir, tmpdir } from "os";
import { join } from "path";

export const utilsTests = [
  // Note: Clipboard tests that require user interaction are in clipboard-interactive.test.ts

  defineTest({
    name: "clipboardWriteText and clipboardReadText",
    category: "Utils",
    description: "Test writing and reading text from clipboard",
    async run({ createWindow, log }) {
      const testText = `Test clipboard ${Date.now()}`;

      log("Writing to clipboard");
      Utils.clipboardWriteText(testText);

      log("Reading from clipboard");
      const read = Utils.clipboardReadText();

      expect(read).toBe(testText);
      log(`Clipboard round-trip successful: "${read}"`);

      // Hosted diagnostic on a disposable desktop. Native clipboard providers
      // may re-encode the pixels, so record the returned bytes for decoding.
      const source = "89504e470d0a1a0a0000000d4948445200000002000000010806000000f4227f8a0000000e49444154789c63f8cfc00042ff010ff903fd851199760000000049454e44ae426082";
      Utils.clipboardWriteImage(Uint8Array.from(source.match(/../g)!, byte => parseInt(byte, 16)));
      const png = Utils.clipboardReadImage();
      if (!png) throw new Error("Clipboard returned no PNG");
      const hex = Array.from(png, byte => byte.toString(16).padStart(2, "0")).join("");
      log(`EB_PNG ts ${hex}`);
      expect(hex.startsWith("89504e470d0a1a0a0000000d49484452")).toBe(true);
      const header = new DataView(png.buffer, png.byteOffset, png.byteLength);
      expect(header.getUint32(16)).toBe(2);
      expect(header.getUint32(20)).toBe(1);

      const { window } = await createWindow({
        renderer: "native", html: "<p>Content bounds</p>", activate: false,
        width: 360, height: 240,
      });
      const bounds = window.getContentBounds();
      log(`EB_BOUNDS ts ${JSON.stringify(bounds)}`);
      if (!bounds) throw new Error("No content bounds for a live window");
      expect(bounds.x).toBe(0);
      expect(bounds.y).toBe(0);
      expect(Number.isFinite(bounds.width) && bounds.width > 0).toBe(true);
      expect(Number.isFinite(bounds.height) && bounds.height > 0).toBe(true);
    },
  }),

  defineTest({
    name: "clipboardAvailableFormats",
    category: "Utils",
    description: "Test getting available clipboard formats",
    async run({ log }) {
      // First write some text
      Utils.clipboardWriteText("test");

      log("Getting available formats");
      const formats = Utils.clipboardAvailableFormats();

      expect(Array.isArray(formats)).toBe(true);
      log(`Available formats: ${formats.join(", ")}`);
    },
  }),

  defineTest({
    name: "clipboardClear",
    category: "Utils",
    description: "Test clearing the clipboard",
    async run({ log }) {
      // First write some text
      Utils.clipboardWriteText("text to clear");

      log("Clearing clipboard");
      Utils.clipboardClear();

      const text = Utils.clipboardReadText();
      // After clear, should be empty or null
      expect(!text || text === "").toBe(true);
      log("Clipboard cleared successfully");
    },
  }),

  defineTest({
    name: "showNotification",
    category: "Utils",
    description: "Test showing a desktop notification",
    async run({ log }) {
      log("Showing notification");
      Utils.showNotification({
        title: "Test Notification",
        body: "This is a test notification from the integration tests",
        subtitle: "Electrobun Tests",
        silent: true, // Don't make sound during tests
      });

      // Give notification time to show
      await sleep(500);
      log("Notification sent (verify visually if needed)");
    },
  }),

  defineTest({
    name: "openExternal",
    category: "Utils",
    description: "Test opening external URL (skipped to avoid opening browser)",
    async run({ log }) {
      // We skip actually calling this to avoid opening the browser during tests
      // But we verify the function exists
      expect(typeof Utils.openExternal).toBe("function");
      log("openExternal function exists (skipped actual call)");
    },
  }),

  defineTest({
    name: "openPath",
    category: "Utils",
    description: "Test opening path (skipped to avoid opening finder)",
    async run({ log }) {
      // We skip actually calling this to avoid side effects
      expect(typeof Utils.openPath).toBe("function");
      log("openPath function exists (skipped actual call)");
    },
  }),

  defineTest({
    name: "showItemInFolder",
    category: "Utils",
    description: "Test showing item in folder (skipped to avoid opening finder)",
    async run({ log }) {
      expect(typeof Utils.showItemInFolder).toBe("function");
      log("showItemInFolder function exists (skipped actual call)");
    },
  }),

  defineTest({
    name: "moveToTrash",
    category: "Utils",
    description: "Test moving a file to trash",
    async run({ log }) {
      // Use the app's data filesystem: Linux does not support trashing files
      // from system-internal mounts such as /tmp.
      await mkdir(Utils.paths.userData, { recursive: true });
      const tempDir = await mkdtemp(
        join(Utils.paths.userData, "electrobun-test-"),
      );
      const testFile = join(tempDir, "test-trash-file.txt");

      log(`Creating temp file: ${testFile}`);
      await writeFile(testFile, "This file will be moved to trash");

      // Verify file exists
      try {
        await access(testFile);
        log("File created successfully");
      } catch {
        throw new Error("Failed to create temp file");
      }

      // Move to trash
      log("Moving file to trash");
      const result = Utils.moveToTrash(testFile);
      log(`moveToTrash returned: ${result}`);
      expect(result).toBe(true);

      // Verify file no longer exists at original path
      let originalStillExists = true;
      try {
        await access(testFile);
      } catch {
        originalStillExists = false;
      }
      expect(originalStillExists).toBe(false);
      log("File successfully moved to trash");

      // Cleanup temp directory (it should be empty now)
      try {
        const { rmdir } = await import("fs/promises");
        await rmdir(tempDir);
      } catch {
        // Ignore cleanup errors
      }
    },
  }),

  defineTest({
    name: "quit function exists",
    category: "Utils",
    description: "Test that quit function is available",
    async run({ log }) {
      expect(typeof Utils.quit).toBe("function");
      log("quit function exists (not calling it!)");
    },
  }),

  // ---- Paths API tests ----

  defineTest({
    name: "paths object exists",
    category: "Utils",
    description: "Test that Utils.paths is available",
    async run({ log }) {
      expect(typeof Utils.paths).toBe("object");
      expect(Utils.paths !== null).toBe(true);
      log("Utils.paths is an object");
    },
  }),

  defineTest({
    name: "paths.home matches os.homedir()",
    category: "Utils",
    description: "Test that paths.home returns the correct home directory",
    async run({ log }) {
      const result = Utils.paths.home;
      expect(typeof result).toBe("string");
      expect(result).toBe(homedir());
      log(`paths.home = "${result}"`);
    },
  }),

  defineTest({
    name: "paths.temp matches os.tmpdir()",
    category: "Utils",
    description: "Test that paths.temp returns the correct temp directory",
    async run({ log }) {
      const result = Utils.paths.temp;
      expect(typeof result).toBe("string");
      expect(result).toBe(tmpdir());
      log(`paths.temp = "${result}"`);
    },
  }),

  defineTest({
    name: "paths OS directories return non-empty strings",
    category: "Utils",
    description: "Test that all OS-level path getters return non-empty strings",
    async run({ log }) {
      const osKeys = [
        "appData",
        "config",
        "cache",
        "logs",
        "documents",
        "downloads",
        "desktop",
        "pictures",
        "music",
        "videos",
      ] as const;

      for (const key of osKeys) {
        const value = Utils.paths[key];
        expect(typeof value).toBe("string");
        expect(value.length > 0).toBe(true);
        log(`paths.${key} = "${value}"`);
      }
    },
  }),

  defineTest({
    name: "paths app-scoped directories return non-empty strings",
    category: "Utils",
    description:
      "Test that userData, userCache, userLogs return paths based on version.json",
    async run({ log }) {
      const appKeys = ["userData", "userCache", "userLogs"] as const;

      for (const key of appKeys) {
        const value = Utils.paths[key];
        expect(typeof value).toBe("string");
        expect(value.length > 0).toBe(true);
        log(`paths.${key} = "${value}"`);
      }

      // App-scoped paths should contain an identifier-like segment
      // (e.g. "some.app.identifier") and not just be the base OS dir
      expect(Utils.paths.userData.length > Utils.paths.appData.length).toBe(
        true,
      );
      expect(Utils.paths.userCache.length > Utils.paths.cache.length).toBe(
        true,
      );
      expect(Utils.paths.userLogs.length > Utils.paths.logs.length).toBe(true);
      log("App-scoped paths are longer than their base OS dirs");
    },
  }),

  defineTest({
    name: "paths getters are stable across calls",
    category: "Utils",
    description: "Test that repeated access returns the same value",
    async run({ log }) {
      expect(Utils.paths.home).toBe(Utils.paths.home);
      expect(Utils.paths.downloads).toBe(Utils.paths.downloads);
      expect(Utils.paths.userData).toBe(Utils.paths.userData);
      log("All tested paths return stable values");
    },
  }),
];
