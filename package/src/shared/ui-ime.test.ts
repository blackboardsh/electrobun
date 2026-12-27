import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { compileNativeCppHarness } from "../../scripts/native-cpp-harness.mjs";

test("native IME cursor offsets, duplicate result suppression and XIM commits", () => {
	const root = resolve(import.meta.dirname, "../..");
	const directory = mkdtempSync(join(tmpdir(), "electrobun-ime-"));
	try {
		const executable = join(directory, process.platform === "win32" ? "ime.exe" : "ime");
		compileNativeCppHarness({ root, source: join(root, "src/native/shared/ui_ime_test.cpp"), executable });
		const run = spawnSync(executable, [], { encoding: "utf8", windowsHide: true, timeout: 20_000 });
		expect(run.error).toBeUndefined();
		expect(run.status, run.stderr).toBe(0);
	} finally {
		rmSync(directory, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
	}
}, process.platform === "win32" ? 300_000 : 150_000);
