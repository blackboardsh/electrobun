import { test, expect } from "bun:test";
import { spawnSync } from "node:child_process";

test("hidden tags initialize once, transfer native focus and retire stale children", () => {
	const result = spawnSync(process.execPath, [import.meta.dir + "/__tests__/webviewTagLifecycle.ts"], {
		encoding: "utf8", timeout: 10000,
	});
	expect(result.error).toBeUndefined();
	expect(result.status, result.stderr).toBe(0);
});
