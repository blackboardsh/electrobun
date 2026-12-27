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

function sources(...paths) {
	return Object.fromEntries(paths.map(file => [file, readFileSync(new URL("../src/" + file, import.meta.url), "utf8")]));
}

test("C supervisor linkage and generated manifest reach both supervisor bindings and delta installation", () => {
	const files = sources("core/sidecar_spawn.c", "core/sidecar_abi.zig", "core/sidecar_manifest.zig",
		"config/sidecars.ts", "config/stage-sidecars.ts", "extractor/headless-installer.integration.test.mjs");
	const spawn = check("core/sidecar_spawn.c", files);
	assert.deepEqual(targets(spawn, "core-sidecars"), ["linux", "macos", "win"]);
	assert.deepEqual(spawn.recommendations.find(r => r.suite === "test:unit").chain, [
		src + "core/sidecar_spawn.c", src + "core/sidecar_abi.zig", src + "sdks/main/proc/sidecarNative.ts",
	]);
	const manifest = check("config/sidecars.ts", files);
	assert.deepEqual(manifest.recommendations.find(r => r.suite === "core-sidecars").chain, [
		src + "config/sidecars.ts", src + "config/stage-sidecars.ts", "@Resources/sidecars/sidecars.json",
		src + "core/sidecar_manifest.zig", src + "core/sidecar_abi.zig",
	]);
	assert.deepEqual(targets(manifest, "headless-installer"), ["linux", "macos", "win"]);
	assert.ok(manifest.testFiles.includes(src + "extractor/headless-installer.integration.test.mjs"));
	assert.ok(manifest.fallback.length);
	assert.ok(check("core/sidecar_abi.zig", files).fallback.length);
});

test("shared RPC vectors reach both protocol tests and the packaged Zig echo app through -Mrpc", () => {
	const vectors = "sdks/zig/sidecar-protocol-v1.json";
	const files = sources(vectors, "sdks/zig/sidecar_rpc.zig", "sdks/main/core/SidecarProtocol.test.ts",
		"sdks/main/__tests__/sidecar-rpc-echo.zig", "sdks/main/__tests__/sidecar-rpc.app.ts");
	const r = check(vectors, files);
	assert.ok(r.fallback.length);
	assert.ok(r.testFiles.includes(src + "sdks/main/core/SidecarProtocol.test.ts"));
	assert.deepEqual(r.recommendations.find(s => s.suite === "sidecar-rpc").chain, [
		src + vectors, src + "sdks/zig/sidecar_rpc.zig", src + "sdks/main/__tests__/sidecar-rpc-echo.zig",
		src + "sdks/main/__tests__/sidecar-rpc.app.ts",
	]);
	assert.deepEqual(targets(r, "test:updater-unit"), ["linux", "macos", "win"]);
});

test("optional Zig SDK helpers trigger staging verification and native binding tests independently", () => {
	for (const name of ["window_state", "sidecar_rpc"]) {
		const file = src + "sdks/zig/" + name + ".zig";
		const tree = { revision: "fixture", files: new Map([[file, ""],
			["package/scripts/stage-zig-sdk.mjs", ""],
			["package/scripts/stage-zig-sdk.test.mjs", 'import { stageZigSdk } from "./stage-zig-sdk.mjs"']]) };
		const r = analyze(tree, tree, [file]);
		assert.ok(r.testFiles.includes("package/scripts/stage-zig-sdk.test.mjs"));
		assert.deepEqual(targets(r, "test:updater-unit"), ["linux", "macos", "win"]);
	}
});

test("both login modules and association metadata reach installed launches through the extractor", () => {
	const files = sources("config/ElectrobunConfig.ts", "core/login_windows.zig", "core/login_linux.zig",
		"extractor/main.zig", "extractor/launch_associations.zig", "extractor/linux_associations.zig",
		"extractor/windows_associations.zig", "extractor/normal-installer.integration.test.mjs");
	for (const file of ["core/login_windows.zig", "core/login_linux.zig", "config/ElectrobunConfig.ts",
		"extractor/linux_associations.zig", "extractor/windows_associations.zig"]) {
		const r = check(file, files);
		assert.deepEqual(targets(r, "native-installer-lifecycle"), ["linux", "win"]);
		assert.ok(r.recommendations.find(s => s.suite === "native-installer-lifecycle").chain.includes(src + "extractor/main.zig"));
		assert.ok(r.testFiles.includes(src + "extractor/normal-installer.integration.test.mjs"));
	}
});

test("a shared relaunch change reaches the named launcher module, fixture and installed flow", () => {
	const r = check("core/relaunch.zig", sources("core/relaunch.zig", "launcher/main.zig",
		"launcher/relaunch_fixture.zig", "launcher/arguments.integration.test.mjs"));
	for (const suite of ["launcher-relaunch", "launcher-arguments", "test:updater-lifecycle"]) {
		assert.deepEqual(targets(r, suite), ["linux", "macos", "win"]);
	}
	assert.deepEqual(targets(r, "native-installer-lifecycle"), ["linux", "win"]);
});

test("lifecycle and Save As changes reach SDKs and native platform checks", () => {
	const life = check("sdks/main/proc/lifecycle.ts", sources("sdks/main/proc/lifecycle.ts", "sdks/main/core/Lifecycle.test.ts"));
	assert.ok(life.testFiles.includes(src + "sdks/main/core/Lifecycle.test.ts"));
	assert.deepEqual(targets(life, "spark-kitchen"), ["linux", "macos", "win"]);
	const save = check("core/save_as.zig", { "core/save_as.zig": "", "sdks/main/proc/saveAs.ts": "",
		"sdks/main/proc/saveAs.test.ts": 'import "./saveAs"' });
	assert.ok(save.testFiles.includes(src + "sdks/main/proc/saveAs.test.ts"));
	assert.deepEqual(targets(save, "sdk-architecture"), ["linux", "macos", "win"]);
	const native = check("native/macos/save_as.h", { "native/macos/save_as.h": "",
		"native/macos/nativeWrapper.mm": '#include "save_as.h"', "native/macos/save_as.test.mm": '#include "save_as.h"' });
	assert.ok(native.testFiles.includes(src + "native/macos/save_as.test.mm"));
	assert.deepEqual(targets(native, "test:vm"), ["macos"]);
	assert.ok(native.fallback.length);
});

test("the packaged Spark sidecar probe depends on the supervisor and the teardown witness", () => {
	const files = sources("core/sidecar_spawn.c", "core/sidecar_abi.zig", "hop/native/sidecars.zig",
		"hop/native/fixture/sidecar/witness.c", "hop/native/test-sidecars.mjs");
	for (const file of ["core/sidecar_spawn.c", "hop/native/fixture/sidecar/witness.c"]) {
		const r = check(file, files);
		assert.deepEqual(targets(r, "spark-sidecars"), ["macos"]);
		assert.ok(r.testFiles.includes(src + "hop/native/test-sidecars.mjs"));
	}
});

test("Core features reach the native bindings, Spark host and guest, and TypeScript contract tests", () => {
	for (const [feature, binding, host, guestTest, odin] of [
		["webview_lifecycle", "webviewLifecycle", "view_lifecycle", "test-view-lifecycle", "webview_lifecycle"],
		["file_drag", "fileDrag", "file_drag", "test-bindings", "drag_files"],
	]) {
		const core = "core/" + feature + ".zig";
		const ts = "sdks/main/proc/" + binding;
		const go = "sdks/go/" + feature;
		const tests = [ts + ".test.ts", go + "_test.go", "sdks/odin/" + odin + "_test.odin",
			"browser/hop/" + guestTest + ".mjs", "browser/hop/test-surface.mjs"];
		const r = check(core, sources(core, ts + ".ts", go + ".go", "sdks/zig/electrobun.zig",
			"hop/native/" + host + ".zig", ...tests));
		for (const file of tests) assert.ok(r.testFiles.includes(src + file), file);
		assert.deepEqual(targets(r, "spark-bindings"), ["linux"]);
		assert.ok(r.fallback.length);
		for (const suite of ["sdk-architecture", "test:updater-unit", "spark-kitchen", "test:unit"]) {
			assert.deepEqual(targets(r, suite), ["linux", "macos", "win"]);
		}
	}
});

test("shared browser callback ABI fans out to all engines while GTK drag changes stay Linux-specific", () => {
	const header = "native/shared/webview_lifecycle.h";
	const drag = "native/linux/native_file_drag.h";
	const files = sources(header, drag, "native/linux/webkit_lifecycle.h", "native/win/webview2_navigation.h",
		"native/macos/webview_lifecycle.h", "native/linux/nativeWrapper.cpp", "native/win/nativeWrapper.cpp",
		"native/macos/nativeWrapper.mm", "native/shared/webview_lifecycle_test.cpp",
		"shared/webview-lifecycle-native.test.ts", "native/linux/tests/native_file_drag_test.cpp",
		"native/linux/tests/run_native_file_drag.sh");
	const shared = check(header, files);
	assert.deepEqual(targets(shared, "test:vm"), ["linux", "macos", "win"]);
	assert.ok(shared.testFiles.includes(src + "shared/webview-lifecycle-native.test.ts"));
	const linux = check(drag, files);
	assert.deepEqual(targets(linux, "test:vm"), ["linux"]);
	assert.deepEqual(targets(linux, "spark-host"), ["linux"]);
	assert.ok(linux.testFiles.includes(src + "native/linux/tests/native_file_drag_test.cpp"));
	for (const r of [linux, shared]) {
		assert.ok(r.fallback.length);
		assert.deepEqual(targets(r, "sdk-architecture"), ["linux", "macos", "win"]);
	}
});

test("desktop relaunch uses the shipped Core and launcher while Kitchen runs the packaged Spark probe", () => {
	const desktop = "package/scripts/desktop-relaunch.test.mjs";
	const fixture = "package/scripts/fixtures/desktop-relaunch.zig";
	const spark = src + "hop/native/test-relaunch.mjs";
	const app = src + "hop/native/fixture/relaunch/main.ts";
	const tree = { revision: "fixture", files: new Map([desktop, fixture, spark, app, src + "launcher/main.zig",
		src + "core/main.zig", src + "core/relaunch.zig", src + "hop/native/spark-bundle.mjs",
		src + "sdks/hop/lifecycle.ts"].map(file => [file, readFileSync(new URL("../../" + file, import.meta.url), "utf8")])) };
	const all = ["linux", "macos", "win"];
	for (const file of [desktop, fixture, src + "core/main.zig", src + "launcher/main.zig", src + "core/relaunch.zig"]) {
		const r = analyze(tree, tree, [file]);
		assert.ok(r.testFiles.includes(desktop), file);
		for (const suite of ["launcher-arguments", "launcher-relaunch"]) assert.deepEqual(targets(r, suite), all);
		if (file === desktop || file === fixture) assert.ok(r.fallback.length);
		else assert.ok(r.testFiles.includes(spark), file);
	}
	for (const file of [app, spark, src + "sdks/hop/lifecycle.ts", src + "hop/native/spark-bundle.mjs"]) {
		const r = analyze(tree, tree, [file]);
		assert.ok(r.testFiles.includes(spark), file);
		assert.deepEqual(targets(r, "spark-kitchen"), all);
		assert.equal(r.requiredCoverage, "full");
	}
	const other = src + "unknown/main.ts";
	tree.files.set(other, "");
	const unrelated = analyze(tree, tree, [other]);
	assert.ok(!unrelated.testFiles.includes(spark));
	assert.ok(unrelated.fallback.length);
});
