import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { join } from "node:path";

test("Dock owns menu data, rolls back failed replacements, validates progress, and removes listeners", () => {
	// Isolate native mocks from the other SDK tests in the full test process.
	const result = spawnSync(process.execPath, [
		join(import.meta.dirname, "../__tests__/dock.fixture.ts"),
	], { encoding: "utf8", timeout: 20000 });
	expect(result.error).toBeUndefined();
	expect(result.status, `${result.stdout}\n${result.stderr}`).toBe(0);
});

test("Dock returns unsupported in macOS workers without native FFI", () => {
	const result = spawnSync(process.execPath, [
		join(import.meta.dirname, "../__tests__/dock.fixture.ts"), "--without-ffi",
	], { encoding: "utf8", timeout: 20000 });
	expect(result.error).toBeUndefined();
	expect(result.status, `${result.stdout}\n${result.stderr}`).toBe(0);
});
