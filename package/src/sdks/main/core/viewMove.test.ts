import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

test("a moved page and surface survive source close and retire once with the destination", () => {
	const result = spawnSync(process.execPath, [
		fileURLToPath(new URL("../__tests__/viewMove.fixture.ts", import.meta.url)),
	], { encoding: "utf8", timeout: 10_000 });
	expect(result.error).toBeUndefined();
	expect(result.status, result.stderr).toBe(0);
});
