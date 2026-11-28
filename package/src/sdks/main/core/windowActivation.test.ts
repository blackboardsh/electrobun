import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

// Keep native-module mocks in an isolated process so they cannot leak into other SDK tests.
for (const setting of ["default", "true", "false"]) {
	test(`initial window activation honors runtime ${setting} and explicit window choices`, () => {
		const result = spawnSync(process.execPath, [
			fileURLToPath(new URL("../__tests__/windowActivation.fixture.ts", import.meta.url)), setting,
		], { encoding: "utf8", timeout: 10_000 });
		expect(result.error).toBeUndefined();
		expect(result.status, result.stderr).toBe(0);
	});
}
