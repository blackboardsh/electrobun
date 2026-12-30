import { afterEach, describe, expect, test } from "bun:test";
import { cpSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { spawnSync } from "node:child_process";

const temporaryDirectories: string[] = [];

afterEach(() => {
	for (const directory of temporaryDirectories.splice(0)) {
		rmSync(directory, { recursive: true, force: true });
	}
});

describe("Utils.quit exit codes", () => {
	test("returns the requested status outside the native host", () => {
		const directory = mkdtempSync(join(tmpdir(), "electrobun-quit-test-"));
		temporaryDirectories.push(directory);
		const fixture = join(directory, "quit.mjs");
		// Stage only the sources a headless caller needs. A local devkit build
		// can otherwise mask an eager dependency on preload/.generated.
		const src = join(import.meta.dirname, "../../..");
		for (const path of ["sdks/main", "shared"]) {
			cpSync(join(src, path), join(directory, path), { recursive: true });
		}
		writeFileSync(fixture, 'import { quit } from "./sdks/main/core/Utils.ts";\nquit(7);\n');

		const result = spawnSync(process.execPath, [fixture], {
			cwd: directory,
			encoding: "utf8",
		});
		expect(result.error).toBeUndefined();
		expect(result.status, `Child output:\n${result.stdout}\n${result.stderr}`).toBe(7);
	});

	test("forwards the requested status to native graceful shutdown", () => {
		const source = readFileSync(
			join(import.meta.dirname, "../core/Utils.ts"),
			"utf8",
		);
		expect(source).toContain(
			"ffi.request.quitGracefully({ code, timeoutMs: 5000 });",
		);
		expect(source).toContain("quit(code ?? 0);");
	});
});
