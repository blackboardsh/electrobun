import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { join } from "node:path";

for (const scenario of ["launch", "streams", "lifecycle", "restricted", "fatal"]) {
	test(`Sidecar ${scenario}`, () => {
		// Keep FFI mocks local to this process.
		const result = spawnSync(process.execPath, [
			join(import.meta.dirname, "../__tests__/sidecar.fixture.ts"), scenario,
		], { encoding: "utf8", timeout: 10_000 });
		expect(result.error).toBeUndefined();
		expect(result.status, result.stdout + result.stderr).toBe(0);
	});
}
