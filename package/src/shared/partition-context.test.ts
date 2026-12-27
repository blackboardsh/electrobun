import { describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { compileNativeCppHarness } from "../../scripts/native-cpp-harness.mjs";

const nativeRoot = join(import.meta.dirname, "../native");
const sharedHeader = readFileSync(
	join(nativeRoot, "shared/partition_context.h"),
	"utf8",
);

describe("CEF partition request contexts", () => {
	test("isolates profiles, retries failures and registers both resource schemes", () => {
		const root = join(import.meta.dirname, "../..");
		const scratch = mkdtempSync(join(tmpdir(), "electrobun-partition-"));
		try {
			const source = join(nativeRoot, "shared/partition_context_test.cpp");
			const executable = join(scratch, process.platform === "win32" ? "partition.exe" : "partition");
			compileNativeCppHarness({ root, source, executable });
			const run = spawnSync(executable, { encoding: "utf8", windowsHide: true, timeout: 10_000 });
			expect(run.status, run.error?.message ?? run.stderr).toBe(0);
			expect(run.stdout).toContain("partition_context_test: passed");
		} finally {
			rmSync(scratch, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 });
		}
	}, process.platform === "win32" ? 300_000 : 150_000);

	test("selects the global profile only for persist:default", () => {
		const defaultSelection = sharedHeader.indexOf(
			'if (identifier == "persist:default")',
		);
		const namedPersistentSelection = sharedHeader.indexOf(
			"// Reuse cached context for persist:* partitions only.",
		);

		expect(defaultSelection).toBeGreaterThan(-1);
		expect(defaultSelection).toBeLessThan(namedPersistentSelection);
		expect(
			sharedHeader.slice(defaultSelection, namedPersistentSelection),
		).toContain("CefRequestContext::GetGlobalContext()");
	});

	test.each([
		["macos/nativeWrapper.mm"],
		["win/nativeWrapper.cpp"],
		["linux/nativeWrapper.cpp"],
	])("routes %s through the shared partition policy", (relativePath) => {
		const source = readFileSync(join(nativeRoot, relativePath), "utf8");
		expect(source).toContain('#include "../shared/partition_context.h"');
		expect(source).toContain(
			"electrobun::getOrCreateRequestContextForPartition(",
		);
	});
});
