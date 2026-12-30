import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

test("BrowserWindow effects preserve visibility and forward movement until disabled or closed", () => {
	const result = spawnSync(process.execPath, [
		fileURLToPath(new URL("../__tests__/windowEffects.fixture.ts", import.meta.url)),
	], { encoding: "utf8", timeout: 10_000 });
	expect(result.error).toBeUndefined();
	expect(result.status, result.stderr).toBe(0);
});
