import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { join } from "node:path";

// Isolate the mocked FFI boundary from the other SDK tests.
test("GPU UI disposes mounts, subscriptions and input caches with their owners", () => {
	const result = spawnSync(process.execPath, [join(import.meta.dirname, "uiLifecycle.fixture.ts")], {
		encoding: "utf8", timeout: 15000, windowsHide: true,
	});
	expect(result.error).toBeUndefined();
	expect(result.status, result.stdout + result.stderr).toBe(0);
	expect(result.stdout).toContain("PASS GPU UI lifecycle");
}, 20000);
