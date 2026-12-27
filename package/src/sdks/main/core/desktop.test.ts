import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

test("navigation, focus and window helpers dispatch to the correct live objects", () => {
	// Isolate mocked FFI and event modules from the rest of the suite.
	const fixture = fileURLToPath(new URL("../__tests__/desktop.fixture.ts", import.meta.url));
	const result = spawnSync(process.execPath, [fixture], { encoding: "utf8", timeout: 10_000 });
	expect(result.error).toBeUndefined();
	expect(result.status, result.stderr).toBe(0);
});
