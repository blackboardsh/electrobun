import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { join } from "node:path";
import { relaunchArguments } from "../proc/lifecycle";

test("login approval and relaunch preserve a veto and release failed requests", () => {
	// Isolate native and event mocks from other users of the same SDK.
	const run = spawnSync(process.execPath, [join(import.meta.dirname, "../__tests__/lifecycle.fixture.ts")], {
		encoding: "utf8", timeout: 10_000,
	});
	expect(run.error).toBeUndefined();
	expect(run.status, run.stdout + run.stderr).toBe(0);
});

test("relaunch limits are on encoded bytes, including quotes and escapes", () => {
	expect(relaunchArguments(["a".repeat(65532)])?.length).toBe(65536);
	expect(relaunchArguments(["a".repeat(65533)])).toBeNull();
	expect(relaunchArguments(["\n".repeat(32767)])).toBeNull();
	expect(relaunchArguments(["\ud800"])).toBeNull();
	expect(relaunchArguments(["📖"])).not.toBeNull();
	expect(relaunchArguments(new Array(4096).fill(""))).not.toBeNull();
});
