import { expect, test } from "bun:test";
import { fileURLToPath } from "node:url";

test.each(["typed", "legacy"])("WebGPU adapter browser compatibility with %s native callbacks", (mode) => {
	// Native module mocks stay inside a separate process so they cannot replace
	// the real SDK modules for other tests running in the same Bun worker.
	const result = Bun.spawnSync([
		process.execPath,
		"test",
		fileURLToPath(new URL("./__tests__/webgpuAdapter.fixture.ts", import.meta.url)),
	], {
		timeout: 20_000,
		env: { ...process.env, ELECTROBUN_TEST_WGPU_LEGACY: mode === "legacy" ? "1" : "0" },
	});
	if (result.exitCode !== 0) {
		throw new Error(new TextDecoder().decode(result.stdout) + new TextDecoder().decode(result.stderr));
	}
	expect(result.exitCode).toBe(0);
}, 25_000);
