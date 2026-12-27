import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { analyze, compareFailures, plan } from "./test-impact.mjs";

const src = "package/src/";
function check(input, files) {
	const tree = { revision: "fixture", files: new Map(Object.entries(files).map(([f, text]) => [src + f, text])) };
	const result = analyze(tree, tree, [src + input]);
	assert.equal(result.requiredCoverage, "full");
	assert.equal(result.advisoryOnly, true);
	return result;
}
function targets(result, suite) {
	return result.recommendations.filter(r => r.suite === suite).map(r => r.platform).sort();
}

test("follows a quoted native include through a header to a wrapper, fixture and source contract", () => {
	const r = check("native/shared/leaf.h", {
		"native/shared/leaf.h": "#include \"parent.h\"",
		"native/shared/parent.h": "#include \"leaf.h\"",
		"native/shared/parent_test.cpp": "#include \"parent.h\"",
		"native/win/nativeWrapper.cpp": "#include \"../shared/parent.h\"",
		"shared/parent.test.ts": "readFileSync(join(root, 'native/win/nativeWrapper.cpp'))",
	});
	assert.deepEqual(targets(r, "test:vm"), ["win"]);
	assert.deepEqual(targets(r, "architecture-checks"), ["win"]);
	assert.deepEqual(targets(r, "test:native-symbol-contract"), ["linux"]);
	assert.ok(r.testFiles.includes(src + "shared/parent.test.ts"));
	assert.ok(r.testFiles.includes(src + "native/shared/parent_test.cpp"));
	assert.deepEqual(r.recommendations.find(r => r.suite === "test:vm").chain, [
		src + "native/shared/leaf.h", src + "native/shared/parent.h", src + "native/win/nativeWrapper.cpp",
	]);
});

test("the standalone Linux shortcut object reaches its own native fixture and both renderer lanes", () => {
	const paths = ["native/linux/global_shortcuts.cpp", "native/linux/global_shortcuts.h",
		"shared/linux-global-shortcuts.test.ts"];
	const sources = Object.fromEntries(paths.map(p => [p,
		readFileSync(new URL("../src/" + p, import.meta.url), "utf8")]));
	for (const file of paths.slice(0, 2)) {
		const r = check(file, sources);
		assert.deepEqual(targets(r, "test:vm"), ["linux"]);
		assert.deepEqual(targets(r, "desktop-smoke"), ["linux"]);
		assert.ok(r.testFiles.includes(src + "shared/linux-global-shortcuts.test.ts"));
	}
});

test("the real macOS resize queue has the same basename but a different path", () => {
	const paths = ["shared/pending_resize_queue.h", "macos/pending_resize_queue.h",
		"linux/nativeWrapper.cpp", "win/nativeWrapper.cpp", "macos/nativeWrapper.mm"];
	const sources = Object.fromEntries(paths.map(p => ["native/" + p,
		readFileSync(new URL("../src/native/" + p, import.meta.url), "utf8")]));
	assert.deepEqual(targets(check("native/shared/pending_resize_queue.h", sources), "test:vm"), ["linux", "win"]);
	assert.deepEqual(targets(check("native/macos/pending_resize_queue.h", sources), "test:vm"), ["macos"]);
});

test("zig local dependencies reach named modules, native hosts and mobile consumers", () => {
	const r = check("shared/colors.zig", {
		"shared/colors.zig": "",
		"ui-core/src/root.zig": 'const colors = @import("../../shared/colors.zig");',
		"hop/native/main.zig": 'const ui = @import("electrobun_ui");',
		"hop/native/host_test.zig": 'const host = @import("main.zig");',
	});
	assert.deepEqual(targets(r, "ui-core"), ["linux", "macos", "win"]);
	assert.deepEqual(targets(r, "mobile-android-probe"), ["linux"]);
	assert.ok(r.testFiles.includes(src + "hop/native/host_test.zig"));
});

test("generated full and sandboxed preload reach the consumer even without built files", () => {
	for (const entry of ["index.ts", "index-sandboxed.ts"]) {
		const r = check("shared/bridge.ts", {
			"shared/bridge.ts": "",
			["preload/" + entry]: 'export * from "../shared/bridge.js"',
			"sdks/main/proc/native.ts": 'import { preload } from "../../../preload/.generated/compiled"',
			"sdks/main/proc/client.test.ts": 'import("./native")',
		});
		assert.deepEqual(targets(r, "desktop-smoke"), ["linux", "macos", "win"]);
		assert.ok(r.testFiles.includes(src + "sdks/main/proc/client.test.ts"));
	}
});

test("SDK staging, shader generation and ABI have cross-language consumers", () => {
	const sdk = check("sdks/hop/example.ts", { "sdks/hop/example.ts": "" });
	assert.deepEqual(targets(sdk, "mobile-ios-probe"), ["macos"]);
	assert.ok(sdk.recommendations.find(r => r.suite === "mobile-ios-probe").chain.includes(src + "browser/hop/build.mjs"));
	const shader = check("ui-core/src/render/ui.wgsl", {
		"ui-core/src/render/ui.wgsl": "",
		"hop/native/smoke_test.zig": 'const app = @import("main.zig");',
		"hop/native/main.zig": "",
	});
	assert.ok(shader.testFiles.includes(src + "hop/native/smoke_test.zig"));
	const ffi = check("core/main.zig", { "core/main.zig": "", "shared/native-symbol-contract.test.ts": "" });
	assert.ok(ffi.fallback.length);
	assert.ok(ffi.testFiles.includes(src + "shared/native-symbol-contract.test.ts"));
	assert.deepEqual(targets(ffi, "test:core-synchronization"), ["linux", "macos", "win"]);
});

test("unknown, configuration, empty and unavailable baselines retain full coverage", () => {
	for (const p of ["experimental/new.zig", "ui-core/build.zig", "shared/zig-version.ts"]) {
		assert.ok(check(p, { [p]: "" }).fallback.length);
	}
	const tree = { files: new Map() };
	for (const result of [analyze(tree, tree, []), analyze(tree, tree, [".github/workflows/release.yml"]),
		plan(tmpdir(), undefined)]) {
		assert.equal(result.requiredCoverage, "full");
		assert.ok(result.fallback.length);
	}
});

test("reads both Git revisions from package cwd, including renames, deletions and uncommitted edits", t => {
	const root = mkdtempSync(join(tmpdir(), "eb-impact-"));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const git = (...args) => execFileSync("git", ["-c", "user.email=test@example.com", "-c", "user.name=test",
		"-c", "commit.gpgsign=false", ...args], { cwd: root, encoding: "utf8" }).trim();
	git("init", "-q");
	function put(name, content) {
		const file = join(root, src, name);
		mkdirSync(dirname(file), { recursive: true });
		writeFileSync(file, content);
		return file;
	}
	const old = put("native/shared/old name.h", "");
	put("native/linux/nativeWrapper.cpp", '#include "../shared/old name.h"');
	put("native/win/nativeWrapper.cpp", '#include "../shared/new.h"');
	git("add", ".");
	git("commit", "-qm", "base");
	renameSync(old, join(dirname(old), "new.h"));
	git("add", ".");
	git("commit", "-qm", "head");
	put("native/win/nativeWrapper.cpp", "");
	const r = plan(join(root, "package"), "HEAD^");
	assert.deepEqual(targets(r, "test:vm"), ["linux", "win"]);
	assert.equal(r.changed.length, 2);
	assert.equal(r.recommendations.find(s => s.platform === "linux" && s.suite === "test:vm").revision, git("rev-parse", "HEAD^"));
	const comparison = compareFailures(r, { head: r.head, failures: ["linux/test:vm", "macos/test:vm", "unknown"] });
	assert.deepEqual(comparison.unpredicted, ["macos/test:vm", "unknown"]);
	assert.throws(() => compareFailures(r, { head: r.base, failures: [] }), /matching head/);
});

test("Hutch compiler pin changes affect the tasks it launches even with unchanged application sources", () => {
	const config = "package/hutch.config.ts";
	const tree = ref => ({ revision: ref, files: new Map([[config, "// @hutch cli=" + ref]]) });
	const r = analyze(tree("old"), tree("new"), [config]);
	assert.deepEqual(targets(r, "test:warren:browser"), ["linux"]);
	for (const suite of ["test:vm", "test:managed-services", "test:warren", "test:native-symbol-contract"]) {
		assert.deepEqual(targets(r, suite), ["linux", "macos", "win"]);
	}
	assert.ok(r.fallback.length, "configuration changes must still retain full policy fallback");
});

test("launcher imports and dynamically bundled fixtures reach their actual command consumers", () => {
	const project = { revision: "head", files: new Map([
		["package/scripts/hutch-launcher.mjs", ""],
		["package/scripts/fixtures/warren-dom.ts", ""],
		["package/scripts/warren-dom.browser.test.mjs",
			'import { selectHutchBinary } from "./hutch-launcher.mjs"; join(root, "scripts/fixtures/warren-dom.ts");'],
		["package/scripts/test-vm.ts", 'import { selectHutchBinary } from "./hutch-launcher.mjs";'],
	]) };
	for (const [path, vm] of [["hutch-launcher.mjs", true], ["fixtures/warren-dom.ts", false]]) {
		const r = analyze(project, project, ["package/scripts/" + path]);
		assert.deepEqual(targets(r, "test:warren:browser"), ["linux"]);
		assert.equal(targets(r, "test:vm").length > 0, vm);
		assert.deepEqual(r.recommendations.find(s => s.suite === "test:warren:browser").chain, [
			"package/scripts/" + path, "package/scripts/warren-dom.browser.test.mjs",
		]);
	}
});
