import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { compileNativeCppHarness } from "../../scripts/native-cpp-harness.mjs";

test("CEF correlates main-frame callbacks and ignores superseded or duplicate completions", () => {
	const root = join(import.meta.dirname, "../..");
	const scratch = mkdtempSync(join(tmpdir(), "electrobun-lifecycle-"));
	try {
		const executable = join(scratch, process.platform === "win32" ? "lifecycle.exe" : "lifecycle");
		const source = join(root, "src/native/shared/webview_lifecycle_test.cpp");
		compileNativeCppHarness({ root, source, executable });
		const run = spawnSync(executable, { encoding: "utf8", windowsHide: true, timeout: 10_000 });
		expect(run.status, run.error?.message ?? run.stderr).toBe(0);
	} finally {
		rmSync(scratch, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 });
	}
}, process.platform === "win32" ? 300_000 : 150_000);
