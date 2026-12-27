import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
const hasXvfb = process.platform === "linux" && spawnSync("which", ["xvfb-run"]).status === 0;

test.skipIf(!hasXvfb)("WebKitGTK reports document lifecycle and enforces the sandbox navigation guard", () => {
	const result = spawnSync("node", ["../../scripts/test-webkit-lifecycle.mjs"], {
		cwd: import.meta.dirname, encoding: "utf8", timeout: 82_000,
	});
	expect(result.status, result.error?.message ?? result.stderr).toBe(0);
}, 85_000);
