import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import test from "node:test";
import { ZIG_VERSION } from "../../package/src/shared/build-dependencies.ts";
import { assertObservationResults, runZigObservations } from "./test-zig-webview-observations.mjs";

const source = resolve(import.meta.dirname, "../src/zig");
const modules = ["webview_observations", "window_size_observation", "fullscreen_observation"];
const names = ["observation_tests.test.collect callback observations"];
for (const name of modules) {
	const file = readFileSync(join(source, name + ".zig"), "utf8");
	for (const [, title] of file.matchAll(/^test "(.+)" \{/gm)) names.push(name + ".test." + title);
}

function transcript(cases = names) {
	return cases.map((name, index) => `${index + 1}/${cases.length} ${name}...OK\n`).join("") +
		`All ${cases.length} tests passed.\n`;
}

test("the Zig root collects all three original suites, independent of discovery order", () => {
	const root = readFileSync(join(source, "observation_tests.zig"), "utf8");
	assert.deepEqual([...root.matchAll(/@import\("(.+)\.zig"\)/g)].map(match => match[1]), modules);
	assert.ok(names.length >= 14);
	assertObservationResults(transcript());
	assertObservationResults(transcript([...names].reverse()).replaceAll("\n", "\r\n"));
	assertObservationResults(transcript().replace(/All (\d+) tests passed\./, "$1 passed; 0 skipped; 0 failed."));
});

test("missing, duplicated, unexpected, skipped and failed cases cannot pass on a zero exit", () => {
	const pass = transcript();
	for (const invalid of [
		transcript(names.slice(1)), transcript(names.slice(0, -1)), pass.replace(names[1], names[2]),
		pass.replace(names[1], "other.test.unrelated"), pass.replace("...OK", "...SKIP"),
		pass.replace("...OK", "...FAIL"), pass.replace("2/", "1/"), pass.slice(pass.indexOf("\n") + 1),
		pass.replace(/All .* passed\./, "13 passed; 1 skipped; 0 failed."), pass + "leak detected\n", "",
	]) assert.throws(() => assertObservationResults(invalid));
});

function fixture(platform = "linux", hostArch = "arm64") {
	const calls = [], checks = [], output = [];
	const responses = [
		{ status: 0, stdout: ZIG_VERSION + "\n" },
		{ status: 0 },
		{ status: 0, stderr: transcript() },
	];
	const scratch = join(source, "test scratch 雪");
	const zig = join(scratch, platform === "win32" ? "zig.exe" : "zig");
	function run() {
		runZigObservations({
			scratch, zig, platform, hostArch,
			spawn(command, args, options) {
				calls.push({ command, args, options });
				return responses.shift();
			},
			checkArchitecture(file, arch) { checks.push([calls.length, file, arch]); },
			logger: { log() {}, error(text) { output.push(text); } },
		});
	}
	return { run, calls, checks, output, responses, scratch, zig };
}

test("one pinned native ReleaseSafe compilation and one execution per host, with Windows PE checks", () => {
	for (const platform of ["linux", "darwin", "win32"]) {
		for (const arch of ["arm64", "x64"]) {
			const { run, calls, checks, output, scratch, zig } = fixture(platform, arch);
			const executable = join(scratch, platform === "win32" ? "observations.exe" : "observations");
			run();
			assert.deepEqual(calls.map(({ command, args }) => [command, args]), [
				[zig, ["version"]],
				[zig, ["test", join(source, "observation_tests.zig"), "-O", "ReleaseSafe",
					"--cache-dir", join(scratch, "cache"), "--test-no-exec", "-femit-bin=" + executable]],
				[executable, []],
			]);
			assert.deepEqual(checks, platform === "win32" ? [[1, zig, arch], [2, executable, arch]] : []);
			assert.equal(calls[1].options.cwd, scratch);
			assert.equal(calls[2].options.cwd, scratch);
			assert.equal(calls[2].options.stdio[2], "pipe");
			assert.deepEqual(output, [transcript().trimEnd()]);
		}
	}
});

test("a wrong compiler, failed compilation, interruption or incomplete result stops validation", () => {
	for (const [index, result, expected] of [
		[0, { status: 0, stdout: "0.0.0" }, /pinned/],
		[1, { status: 1 }, /retained files/],
		[1, { status: null, error: new Error("unavailable") }, /unavailable/],
		[2, { status: null, signal: "SIGTERM" }, /SIGTERM/],
		[2, { status: 1, stderr: transcript() }, /retained files/],
		[2, { status: 0, stderr: "All 1 tests passed.\n" }, /no skips/],
	]) {
		const { run, calls, responses } = fixture();
		responses[index] = result;
		assert.throws(run, expected);
		assert.equal(calls.length, index + 1);
	}
});
