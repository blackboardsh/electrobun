import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync } from "node:fs";
import { rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { setTimeout as delay } from "node:timers/promises";

test("CEF preload injection preserves streamed HTML and drains output exactly once", async () => {
	const root = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
	const directory = mkdtempSync(join(tmpdir(), "electrobun-cef-response-filter-"));
	try {
		const executable = join(directory, process.platform === "win32" ? "cef-response-filter.exe" : "cef-response-filter");
		const compiler = process.env["ZIG_BINARY"] || join(root, "vendors/zig", process.platform === "win32" ? "zig.exe" : "zig");
		const target = process.platform === "win32"
			? ["-target", process.arch === "arm64" ? "aarch64-windows-gnu" : "x86_64-windows-gnu"] : [];
		const build = spawnSync(compiler, ["c++", "-std=c++17", "-O2", ...target,
			join(root, "src/native/shared/cef_response_filter.test.cpp"), "-o", executable],
			{ encoding: "utf8", windowsHide: true, timeout: 120_000 });
		expect(build.error).toBeUndefined();
		expect(build.status, build.stderr).toBe(0);
		const run = spawnSync(executable, [], { encoding: "utf8", windowsHide: true, timeout: 20_000 });
		expect(run.error).toBeUndefined();
		expect(run.status, run.stderr).toBe(0);
		expect(run.stdout).toContain("PASS");
	} finally {
		// mkdtemp owns exactly this test directory; never remove build caches.
		expect(dirname(resolve(directory))).toBe(resolve(tmpdir()));
		for (let attempt = 0; ; attempt++) {
			try { await rm(directory, { recursive: true, force: true }); break; }
			catch (error) { if (attempt >= 20) throw error; await delay(100); }
		}
	}
}, 150_000);
