import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync } from "node:fs";
import { rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { setTimeout as delay } from "node:timers/promises";
import { compileNativeCppHarness } from "../../scripts/native-cpp-harness.mjs";

test("native menu command owners survive repeated replacement beyond 16-bit IDs", async () => {
	const root = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
	const directory = mkdtempSync(join(tmpdir(), "electrobun-menu-commands-"));
	try {
		const executable = join(directory, process.platform === "win32" ? "menu-commands.exe" : "menu-commands");
		compileNativeCppHarness({ root, source: join(root, "src/native/shared/menu_commands_test.cpp"), executable });
		const run = spawnSync(executable, [], { encoding: "utf8", windowsHide: true, timeout: 20_000 });
		expect(run.error).toBeUndefined();
		expect(run.status, run.stderr).toBe(0);
		expect(run.stdout).toContain("PASS: 288000 owner-scoped menu allocations");
		console.log(run.stdout.trim());
	} finally {
		// mkdtemp owns exactly this test directory; never remove build caches.
		expect(dirname(resolve(directory))).toBe(resolve(tmpdir()));
		for (let attempt = 0; ; attempt++) {
			try { await rm(directory, { recursive: true, force: true }); break; }
			catch (error) { if (attempt >= 20) throw error; await delay(100); }
		}
	}
}, process.platform === "win32" ? 300_000 : 150_000);
