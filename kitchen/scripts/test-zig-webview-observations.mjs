import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { ZIG_VERSION } from "../../package/src/shared/build-dependencies.ts";
import { assertWindowsBinaryArchitecture } from "../../package/scripts/windows-binary-architecture.mjs";
import { zigCompilerHostArchitecture } from "../../package/scripts/zig-compiler-host.mjs";

const kitchen = resolve(import.meta.dirname, "..");
const source = join(kitchen, "src", "zig");

// A successful Zig exit alone allows skipped tests and even missing imports.
// Derive the expected names independently of the aggregate root. Keep the
// existing coverage floors and pick up new named cases without a test filter.
export function assertObservationResults(stderr) {
	const expected = ["observation_tests.test.collect callback observations"];
	for (const [name, minimum] of [["webview_observations", 6], ["window_size_observation", 4], ["fullscreen_observation", 3]]) {
		const module = readFileSync(join(source, name + ".zig"), "utf8");
		const tests = [...module.matchAll(/^\s*test\s+"([^"\r\n]+)"\s*\{/gm)];
		assert.ok(tests.length >= minimum, "Missing Zig observation tests in " + name);
		for (const [, title] of tests) expected.push(name + ".test." + title);
	}

	const count = expected.length;
	const lines = stderr.trimEnd().split(/\r?\n/);
	const summary = lines.pop();
	assert.ok(summary === `All ${count} tests passed.` || summary === `${count} passed; 0 skipped; 0 failed.`,
		`Expected ${count} passing Zig observation tests with no skips, got ${summary}`);
	// Test discovery order can vary. Verify each numbered result and the full inventory.
	const results = lines.filter(line => /^\d+\/\d+ /.test(line)).map((line, i) => {
		const prefix = `${i + 1}/${count} `;
		assert.ok(line.startsWith(prefix) && line.endsWith("...OK"), "Unexpected Zig observation result: " + line);
		return line.slice(prefix.length, -"...OK".length);
	});
	assert.deepEqual(results.sort(), expected.sort(), "Zig observation tests must each pass exactly once");
}

export function runZigObservations({
	platform = process.platform, hostArch = zigCompilerHostArchitecture(),
	zig = process.env.ZIG_BINARY || join(kitchen, "..", "package", "vendors", "zig", platform === "win32" ? "zig.exe" : "zig"),
	spawn = spawnSync, checkArchitecture = assertWindowsBinaryArchitecture, logger = console,
	scratch,
} = {}) {
	const version = spawn(zig, ["version"], { encoding: "utf8", windowsHide: true });
	assert.equal(version.status, 0, `Could not identify Zig compiler: ${version.error?.message || version.stderr}`);
	assert.equal(version.stdout.trim(), ZIG_VERSION, "Use the pinned release compiler");
	if (platform === "win32") checkArchitecture(zig, hostArch);
	const ownScratch = scratch == null;
	scratch ??= mkdtempSync(join(realpathSync(tmpdir()), "electrobun-zig-observations-"));

	function run(command, args, capture = false) {
		const result = spawn(command, args, {
			cwd: scratch, windowsHide: true, encoding: "utf8",
			stdio: capture ? ["ignore", "inherit", "pipe"] : "inherit",
		});
		if (result.stderr) logger.error(result.stderr.trimEnd());
		if (result.error || result.status !== 0) {
			throw new Error(`Zig callback isolation tests failed (${result.error?.message || result.signal || result.status}); retained files: ${scratch}`);
		}
		return result.stderr;
	}

	const executable = join(scratch, platform === "win32" ? "observations.exe" : "observations");
	logger.log(`[zig-observations] Compiler: Zig ${ZIG_VERSION} ${hostArch}`);
	run(zig, ["test", join(source, "observation_tests.zig"), "-O", "ReleaseSafe",
		"--cache-dir", join(scratch, "cache"), "--test-no-exec", `-femit-bin=${executable}`]);
	if (platform === "win32") checkArchitecture(executable, hostArch);
	logger.log(`[zig-observations] Test executable: ${executable}`);
	assertObservationResults(run(executable, [], true));
	// Preserve the compiler output on failure for diagnostics.
	if (ownScratch) rmSync(scratch, { recursive: true, maxRetries: 5, retryDelay: 200 });
}

if (import.meta.main ?? (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url))) {
	runZigObservations();
}
