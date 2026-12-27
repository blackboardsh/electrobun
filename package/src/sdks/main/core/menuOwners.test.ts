import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

// Bun's module mocks affect subsequent test files. Keep both native and Paths
// replacements in a child so real SDK imports retain their complete exports.
for (const [scenario, label] of [
	["tray-retry", "tray creation retries restore deferred menus and listeners once per native tray"],
	["tray", "tray replacement/removal frees only its own data; submenu containers do not serialize actions"],
	["application-context", "application and context owners stay bounded while preserving repeat clicks"],
] as const) {
	test(label, () => {
		const result = spawnSync(process.execPath, [
			fileURLToPath(new URL("../__tests__/menuOwners.fixture.ts", import.meta.url)), scenario,
		], { encoding: "utf8", timeout: 20000, windowsHide: true });
		expect(result.error).toBeUndefined();
		expect(result.status, `${result.stdout}\n${result.stderr}`).toBe(0);
		expect(result.stdout).toContain(`PASS menu ownership ${scenario}`);
	});
}
