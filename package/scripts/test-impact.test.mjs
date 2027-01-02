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

function trackedFiles(...paths) {
	return { revision: "fixture", files: new Map(paths.map(file =>
		[file, readFileSync(new URL("../../" + file, import.meta.url), "utf8")])) };
}

test("Odin release checks follow the template collection, Kitchen and staged SDK", () => {
	const runner = "package/scripts/test-odin-templates.mjs";
	const helper = "package/scripts/odin-template-sdk.mjs";
	const inputs = [helper, "package/scripts/odin-template-sdk.test.mjs", src + "sdks/odin/electrobun.odin",
		"kitchen/src/odin/main.odin", "templates/odin-example/src/odin/motion_test.odin"];
	const tree = { revision: "current", files: new Map(inputs.map(file => [file, ""])) };
	tree.files.set(runner, 'import { odinTemplateSdk } from "./odin-template-sdk.mjs";');
	for (const input of inputs) {
		const report = analyze(tree, tree, [input]);
		for (const suite of ["test:odin-templates", "test:vm"]) {
			assert.deepEqual(targets(report, suite), ["linux", "macos", "win"], input);
		}
	}
});

test("Kitchen callback tasks follow their own fixtures, compiler pins and lockfile on both trees", () => {
	const languages = {
		rust: ["kitchen/src/rust/window_size_observation.rs", "kitchen/src/rust/fullscreen_observation.rs",
			src + "shared/rust-version.ts"],
		go: ["kitchen/src/go/fullscreen_restoration_test.go", "kitchen/src/go/webview_observations.go",
			src + "shared/go-version.ts"],
		zig: ["kitchen/src/zig/fullscreen_observation.zig", "kitchen/src/zig/webview_observations.zig",
			src + "shared/build-dependencies.ts", "package/scripts/zig-compiler-host.mjs"],
	};
	const runners = Object.keys(languages).map(lang => "kitchen/scripts/test-" + lang + "-webview-observations.mjs");
	const tree = trackedFiles(...runners, ...Object.values(languages).flat());
	for (const [lang, inputs] of Object.entries(languages)) {
		const runner = "kitchen/scripts/test-" + lang + "-webview-observations.mjs";
		const task = "test:" + lang + "-webview-observations";
		for (const input of [...inputs, runner]) {
			const r = analyze(tree, tree, [input]);
			assert.deepEqual(targets(r, task), ["linux", "macos", "win"], input);
			assert.ok(r.testFiles.includes(runner));
			assert.ok(!r.recommendations.some(s => s.suite.endsWith("-webview-observations") && s.suite !== task));
			assert.ok(r.fallback.length, input);
		}
		const without = { ...tree, revision: "absent", files: new Map(tree.files) };
		without.files.delete(runner);
		for (const [before, after] of [[without, tree], [tree, without]]) {
			const r = analyze(before, after, [inputs[0]]);
			assert.equal(r.recommendations.find(s => s.suite === task).revision, tree.revision);
		}
	}
});

test("native Kitchen inputs reach both VM lanes without treating language unit tests as application inputs", () => {
	const vm = "package/scripts/test-vm.ts";
	const sdk = "package/scripts/test-native-sdk-architecture.mjs";
	const inputs = ["kitchen/build.zig", "kitchen/go.mod", "kitchen/Cargo.lock", "kitchen/Cargo.toml",
		"kitchen/electrobun.config.ts"];
	const current = { revision: "both", files: new Map([[vm, ""], [sdk, ""]]), inputPaths: new Set(inputs) };
	const sources = [
		["zig/main.zig", "zig/webview_observations.zig"],
		["go/main.go", "go/fullscreen_restoration.go"],
		["rust/main.rs", "rust/window_size_observation.rs"],
		["odin/main.odin", "odin/window_size_observation/observation.odin"],
	];
	for (const [main, module] of sources) {
		current.files.set("kitchen/src/" + main, main.endsWith(".zig") ? '@import("webview_observations.zig")' : "");
		current.files.set("kitchen/src/" + module, "");
	}
	const unit = "kitchen/src/go/fullscreen_restoration_test.go";
	current.files.set(unit, "");
	const old = { ...current, revision: "primary", files: new Map(current.files) };
	old.files.delete(sdk);
	for (const input of [...inputs, ...sources.flat().map(path => "kitchen/src/" + path)]) {
		for (const [base, head] of [[current, old], [old, current]]) {
			const result = analyze(base, head, [input]);
			for (const suite of ["test:vm", "architecture-checks", "sdk-architecture"]) {
				assert.deepEqual(targets(result, suite), ["linux", "macos", "win"], input);
			}
			const hit = result.recommendations.find(r => r.suite === "sdk-architecture");
			assert.equal(hit.revision, current.revision);
			assert.equal(hit.chain.at(-1), sdk);
		}
	}
	assert.deepEqual(targets(analyze(old, current, [unit]), "sdk-architecture"), []);
});

test("native compiler settings and staged pins reach the corresponding host checks", () => {
	const flags = src + "shared/native-compile-flags.ts";
	const pin = src + "shared/build-dependencies.ts";
	const cef = src + "shared/cef-version.ts";
	const parent = src + "native/linux/tests/run_cef_parent_lifetime.sh";
	const metal = src + "hop/native/test-macos-presenters.sh";
	const current = trackedFiles(parent, metal);
	for (const path of [flags, pin, cef, src + "native/linux/nativeWrapper.cpp", src + "native/win/nativeWrapper.cpp",
		src + "native/macos/nativeWrapper.mm", src + "native/linux/tests/verify_cef_isolated.sh",
		"package/scripts/test-wgpu-cube.mjs"]) current.files.set(path, "");
	current.files.set("package/build.ts", 'import "./src/shared/native-compile-flags";');
	const old = { revision: "older", files: new Map([...current.files, [parent, ""], [metal, ""], ["package/build.ts", ""]]) };
	assert.deepEqual(targets(analyze(old, old, [flags]), "wgpu-cube"), []);
	for (const [base, head] of [[old, current], [current, old]]) {
		const result = analyze(base, head, [flags]);
		assert.deepEqual(targets(result, "wgpu-cube"), ["linux", "macos", "win"]);
		assert.deepEqual(targets(result, "linux-cef-parent"), ["linux"]);
		assert.deepEqual(targets(result, "cef-isolated"), ["linux"]);
		assert.ok(result.fallback.length);
		const dawn = analyze(base, head, [pin]);
		for (const [suite, platform] of [["linux-cef-parent", "linux"], ["spark-metal-presenters", "macos"]]) {
			assert.deepEqual(targets(dawn, suite), [platform]);
			assert.equal(dawn.recommendations.find(r => r.suite === suite).revision, current.revision);
		}
		const browser = analyze(base, head, [cef]);
		assert.deepEqual(targets(browser, "linux-cef-parent"), ["linux"]);
		assert.deepEqual(targets(browser, "spark-metal-presenters"), []);
	}
});

test("SDK projection, shader generators and their consuming native checks stay linked", () => {
	const stage = "package/scripts/stage-zig-sdk.mjs";
	const sdkTest = "package/scripts/stage-zig-sdk.test.mjs";
	const shaders = "package/scripts/stage-spark-shaders.mjs";
	const shaderTest = "package/scripts/stage-spark-shaders.test.mjs";
	const fixture = "package/scripts/stage-zig-sdk-fixture.mjs";
	const gpu = src + "hop/native/";
	const inputs = [shaders, gpu + "build-target.py", src + "ui-core/src/render/ui.wgsl",
		gpu + "shader.py", gpu + "component_metal.h", gpu + "component_windows_frame.h"];
	const tree = trackedFiles(stage, sdkTest, shaderTest, fixture, ".github/workflows/release.yml",
		...inputs, gpu + "component_metal_test.mm",
		gpu + "component_presenter.mm", gpu + "test-macos-presenters.sh");
	// Before splitting out the shader producer the SDK test imported both
	// modules directly. Both revision shapes must select the actual consumer.
	const legacy = { ...tree, revision: "combined", files: new Map(tree.files) };
	legacy.files.delete(fixture);
	legacy.files.delete(shaderTest);
	legacy.files.set(sdkTest, 'import "./stage-zig-sdk.mjs";\nimport "./stage-spark-shaders.mjs";');
	for (const input of inputs) {
		const previous = analyze(legacy, legacy, [input]);
		assert.deepEqual(targets(previous, "spark-sdk"), ["linux"], input);
		assert.ok(previous.testFiles.includes(sdkTest), input);
		const r = analyze(tree, tree, [input]);
		const sdk = input !== shaders;
		const generation = input !== gpu + "build-target.py";
		assert.deepEqual(targets(r, "spark-sdk"), sdk ? ["linux"] : [], input);
		assert.equal(r.testFiles.includes(sdkTest), sdk, input);
		assert.deepEqual(targets(r, "spark-shader-generation"), generation ? ["linux"] : [], input);
		assert.equal(r.testFiles.includes(shaderTest), generation, input);
		assert.deepEqual(targets(r, "spark-native-build"), ["linux", "macos", "win"]);
		if ([shaders, gpu + "shader.py", gpu + "component_metal.h", src + "ui-core/src/render/ui.wgsl"].includes(input)) {
			assert.deepEqual(targets(r, "spark-metal-presenters"), ["macos"], input);
		}
		if (input === shaders || input === gpu + "build-target.py") assert.ok(r.fallback.length);
	}
	// This header is only named in the staging list, not the SDK test.
	const header = gpu + "component_windows_frame.h";
	const chain = analyze(tree, tree, [header]).recommendations.find(s => s.suite === "spark-sdk").chain;
	assert.deepEqual(chain, [header, stage, fixture, sdkTest]);
	assert.deepEqual(analyze(legacy, legacy, [header]).recommendations.find(s => s.suite === "spark-sdk").chain,
		[header, stage, sdkTest]);
	const split = analyze(legacy, tree, [shaders]);
	assert.deepEqual(targets(split, "spark-sdk"), ["linux"]);
	assert.deepEqual(targets(split, "spark-shader-generation"), ["linux"]);
});

test("delayed UI frame fixtures follow native headers and their real launch commands", () => {
	const native = src + "native/";
	const cases = [
		["linux/ui_frame.h", "linux/tests/ui_frame_test.cpp", native + "linux/tests/run_ui_frame.sh",
			"linux", ["spark-host", "linux-ui-frame"]],
		["linux/x11_event_source.h", "linux/tests/x11_event_source_test.cpp", native + "linux/tests/run_x11_event_source.sh",
			"linux", ["spark-host", "linux-x11-event-source"]],
		[null, "linux/tests/cef_parent_lifetime_test.cpp", native + "linux/tests/run_cef_parent_lifetime.sh",
			"linux", ["linux-cef-parent"]],
		["shared/windows_ui_frame_schedule.h", "shared/windows_ui_frame_schedule_test.cpp",
			"package/scripts/test-windows-ui-native.js", "win",
			["test:windows-ui-native", "windows-native-harness", "test:vm", "architecture-checks"]],
		[null, "macos/webview_focus.test.mm", "package/scripts/test-macos-webview-focus.mjs",
			"macos", ["test:vm", "architecture-checks"]],
	];
	for (const [header, testName, command, os, suites] of cases) {
		const inputs = [header, testName].filter(Boolean).map(name => native + name);
		const tree = trackedFiles(...inputs, command);
		for (const input of [...inputs, command]) {
			const r = analyze(tree, tree, [input]);
			for (const suite of suites) assert.deepEqual(targets(r, suite), [os], input + " " + suite);
			assert.ok(r.testFiles.includes(command), input);
			assert.equal(r.requiredCoverage, "full");
		}
	}
});

test("X11 resize handles follow the compiled GTK fixture and its Xvfb release step", () => {
	const header = src + "native/linux/window_resize_handles.h";
	const fixture = src + "native/linux/tests/window_resize_handles_test.cpp";
	const runner = "package/scripts/test-linux-window-resize-native.js";
	const release = ".github/workflows/release.yml";
	const tree = trackedFiles(header, fixture, runner, release);
	const suite = "test:linux-window-resize-native";
	for (const input of [header, fixture, runner, release]) {
		const result = analyze(tree, tree, [input]);
		assert.deepEqual(targets(result, suite), ["linux"], input);
		assert.ok(result.testFiles.includes(runner));
		assert.equal(result.requiredCoverage, "full");
		if (input === header) {
			assert.deepEqual(result.recommendations.find(r => r.suite === suite).chain, [header, fixture, runner]);
		}
	}
	const old = { revision: "old", files: new Map(tree.files) };
	for (const prefix of ["xvfb-run -a", "dbus-run-session -- xvfb-run -a"]) {
		old.files.set(release, "  run: " + prefix + " node " + runner);
		assert.deepEqual(targets(analyze(old, old, [release]), suite), ["linux"]);
	}
	old.files.set(release, "  # run: xvfb-run -a node " + runner);
	assert.deepEqual(targets(analyze(old, old, [release]), suite), []);
	assert.deepEqual(targets(analyze(tree, old, [release]), suite), ["linux"]);
});

test("the cross-platform resize queue is exercised by Linux CEF and the Windows native harness", () => {
	const header = src + "native/shared/pending_resize_queue.h";
	const fixture = src + "native/shared/pending_resize_queue_test.cpp";
	const linux = src + "native/linux/tests/run_cef_parent_lifetime.sh";
	const windows = "package/scripts/test-windows-ui-native.js";
	const tree = trackedFiles(header, fixture, linux, windows);
	for (const input of [header, fixture]) {
		const r = analyze(tree, tree, [input]);
		assert.deepEqual(targets(r, "linux-cef-parent"), ["linux"]);
		assert.deepEqual(targets(r, "windows-native-harness"), ["win"]);
		assert.ok(r.testFiles.includes(linux) && r.testFiles.includes(windows));
	}
});

test("Windows pump tickets reach the CEF lifecycle harness through nested native headers", () => {
	const pump = src + "native/shared/windows_cef_pump.h";
	const runner = "package/scripts/test-windows-cef-lifecycle.mjs";
	const tree = trackedFiles(pump, src + "native/shared/windows_cef_pump_test.h",
		src + "native/shared/windows_cef_lifecycle_test.cpp", runner);
	const r = analyze(tree, tree, [pump]);
	assert.deepEqual(targets(r, "test:windows-cef-lifecycle"), ["win"]);
	assert.ok(r.testFiles.includes(runner));
});

test("CEF flags reach their standalone native fixture without linking its stub into the wrappers", () => {
	const shared = src + "native/shared/";
	const header = shared + "chromium_flags.h";
	const stub = shared + "test_stubs/include/cef_command_line.h";
	const fixture = shared + "chromium_flags.test.cpp";
	const runner = "package/scripts/test-cef-remote-debugging.ts";
	const config = "package/hutch.config.ts";
	const workflow = ".github/workflows/release.yml";
	const mac = "package/scripts/macos-release.js";
	const win = "package/scripts/windows-binary-architecture.mjs";
	const pin = src + "shared/build-dependencies.ts";
	const tree = trackedFiles(header, stub, fixture, runner, mac, win, pin, config);
	tree.files.set(workflow, "      - name: Test flags\n        run: hutch test:cef-debug");
	tree.files.set(src + "native/macos/nativeWrapper.mm", '#include "../shared/chromium_flags.h"');
	const old = { revision: "old", files: new Map(tree.files) };
	old.files.delete(runner);
	for (const input of [header, stub, fixture, runner, mac, win, pin, config, workflow]) {
		for (const [before, after] of [[old, tree], [tree, old]]) {
			const r = analyze(before, after, [input]);
			assert.deepEqual(targets(r, "test:cef-debug"), ["linux", "macos", "win"], input);
			const hit = r.recommendations.find(s => s.suite === "test:cef-debug");
			assert.equal(hit.revision, tree.revision);
			assert.ok(r.testFiles.includes(runner));
			if (input === stub || input === header) assert.deepEqual(hit.chain, [input, fixture, runner]);
			if (input === stub) assert.deepEqual(targets(r, "test:vm"), []);
		}
	}
	assert.deepEqual(targets(analyze(old, old, [header]), "test:cef-debug"), []);
});

test("the shared HTML object reaches all three native wrappers and its behavioral tests", () => {
	const native = src + "native/";
	const object = native + "shared/webview_html.cpp";
	const header = native + "shared/webview_html.h";
	const parent = native + "linux/tests/run_cef_parent_lifetime.sh";
	const unit = src + "shared/cef-find-session.test.ts";
	const tree = trackedFiles(object, header, native + "shared/webview_html_test.cpp", unit, parent,
		native + "macos/nativeWrapper.mm", native + "linux/nativeWrapper.cpp", native + "win/nativeWrapper.cpp");
	for (const input of [object, header]) {
		const r = analyze(tree, tree, [input]);
		assert.deepEqual(targets(r, "test:vm"), ["linux", "macos", "win"]);
		assert.deepEqual(targets(r, "linux-cef-parent"), ["linux"]);
		assert.ok(r.testFiles.includes(unit));
		assert.ok(r.testFiles.includes(parent));
	}
});

test("shared asset reads reach the portable CEF programs, Windows wrapper and Linux GIO ownership test", () => {
	const native = src + "native/";
	const reader = native + "shared/asset_read.h";
	const bench = native + "shared/asset_read_bench.cpp";
	const html = native + "shared/webview_html_test.cpp";
	const cef = src + "shared/cef-find-session.test.ts";
	const windows = "package/scripts/test-windows-ui-native.js";
	const gio = native + "linux/view_asset.h";
	const fixture = native + "linux/tests/view_asset_test.cpp";
	const contract = src + "shared/linux-webkit-automation.test.ts";
	const baseline = { revision: "before", files: new Map([
		[cef, 'compileAndRunBehaviorProgram("cef_find_session_test");'],
		[native + "shared/cef_find_session_test.cpp", '#include "cef_find_session.h"'],
		[native + "shared/cef_find_session.h", ""], [contract, 'read("native/linux/nativeWrapper.cpp")'],
		[html, ""], [windows, ""], [native + "win/nativeWrapper.cpp", ""],
	]) };
	const shared = { revision: "shared", files: new Map([...baseline.files,
		[reader, ""], [bench, '#include "asset_read.h"'], [html, '#include "asset_read.h"'],
		[cef, 'compileAndRunBehaviorProgram("webview_html_test", "webview_html.cpp");'],
		[windows, 'const inputs = ["asset_read.h"];'],
		[native + "shared/windows_resource_paths.h", '#include "asset_read.h"'],
		[native + "win/nativeWrapper.cpp", '#include "../shared/windows_resource_paths.h"'],
	]) };
	const current = { revision: "gio", files: new Map([...shared.files,
		[gio, '#include "../shared/asset_read.h"\n#include "../shared/webview_html.h"'],
		[fixture, '#include "../view_asset.h"'],
		[contract, 'read("native/linux/nativeWrapper.cpp"); compile("native/linux/tests/view_asset_test.cpp")'],
		["unrelated/view_asset_test.cpp", ""],
	]) };
	for (const file of [reader, html, cef, native + "shared/cef_find_session.h"]) {
		assert.deepEqual(targets(analyze(baseline, shared, [file]), "cef-find-session"), ["linux", "macos", "win"], file);
	}
	const beforeGio = analyze(baseline, shared, [reader]);
	assert.deepEqual(targets(beforeGio, "asset-read-benchmark"), ["linux", "win"]);
	assert.deepEqual(targets(beforeGio, "test:windows-ui-native"), ["win"]);
	assert.ok(beforeGio.testFiles.includes(cef) && !beforeGio.testFiles.includes(contract));
	for (const input of [reader, gio, fixture]) {
		const result = analyze(shared, current, [input]);
		const vm = result.recommendations.find(s => s.suite === "test:vm" && s.platform === "linux");
		assert.equal(vm?.revision, "gio", input);
		assert.ok(result.testFiles.includes(contract) && result.testFiles.includes(fixture));
		assert.equal(result.requiredCoverage, "full");
		if (input === gio) assert.deepEqual(vm.chain, [gio, fixture, contract]);
	}
	assert.ok(!analyze(shared, current, ["unrelated/view_asset_test.cpp"]).testFiles.includes(contract));
	assert.deepEqual(targets(analyze(shared, current, [bench]), "test:vm"), []);
});

test("dynamic UI frame bindings reach every staged wrapper and the macOS Dawn check", () => {
	const host = src + "ui-core/src/host/electrobun.zig";
	const wgpu = src + "ui-core/src/render/wgpu.zig";
	const verify = "package/scripts/verify-spark-devkit.mjs";
	const testFile = "package/scripts/verify-spark-devkit.test.mjs";
	const wrappers = ["macos/nativeWrapper.mm", "win/nativeWrapper.cpp", "linux/nativeWrapper.cpp"]
		.map(name => src + "native/" + name);
	const tree = trackedFiles(host, wgpu, verify, testFile, ...wrappers, src + "hop/native/test-macos-presenters.sh");
	for (const input of [host, ...wrappers]) {
		const r = analyze(tree, tree, [input]);
		assert.deepEqual(targets(r, "spark-sdk"), ["linux"], input);
		const proof = r.recommendations.find(r => r.suite === "spark-sdk").chain;
		assert.ok(proof.some(file => wrappers.includes(file)), input);
		assert.deepEqual(proof.slice(-2), [verify, testFile]);
	}
	assert.deepEqual(targets(analyze(tree, tree, [wgpu]), "spark-metal-presenters"), ["macos"]);
});

test("Mac Quit and veto coverage follows the menu implementation included in the presenter test", () => {
	const folder = src + "hop/native/";
	const app = folder + "applications.mm";
	const menu = folder + "default_menu_macos_test.mm";
	const runner = folder + "test-macos-presenters.sh";
	const tree = trackedFiles(app, menu, runner);
	for (const input of [app, menu]) {
		const r = analyze(tree, tree, [input]);
		assert.deepEqual(targets(r, "spark-metal-presenters"), ["macos"]);
		assert.deepEqual(r.recommendations.find(s => s.suite === "spark-metal-presenters").chain,
			input === menu ? [menu, runner] : [app, menu, runner]);
	}
});

test("X11 exposure checks follow the real guest, runner, shared bitmap header and Linux view", () => {
	const native = src + "hop/native/";
	const folder = native + "fixture/exposure/";
	const script = folder + "check.sh";
	const inputs = [script, ...["main.ts", "expose.c", "style.css", "view.html"].map(name => folder + name),
		native + "component_device.zig", native + "presenter.zig", native + "component_linux.cpp",
		native + "bitmap.h", src + "native/linux/nativeWrapper.cpp", native + "build-target.py"];
	const windows = native + "component_windows.cpp";
	const tree = trackedFiles(...inputs, windows);
	for (const input of inputs) {
		const report = analyze(tree, tree, [input]);
		assert.deepEqual(targets(report, "spark-x11-exposure"), ["linux"], input);
		assert.equal(report.recommendations.find(r => r.suite === "spark-x11-exposure").chain.at(-1), script);
	}
	assert.deepEqual(targets(analyze(tree, tree, [windows]), "spark-x11-exposure"), []);
});

test("a shared opacity scene selects each real pixel reader, including when removed", () => {
	const native = src + "hop/native/";
	const scene = native + "component_opacity_test.h";
	const tree = trackedFiles(scene, ...["component_linux_test.cpp", "component_windows_test.cpp",
		"component_metal_test.mm", "test-presenters.mjs", "test-macos-presenters.sh"].map(name => native + name));
	const absent = { files: new Map(), revision: "absent" };
	for (const report of [analyze(absent, tree, [scene]), analyze(tree, absent, [scene])]) {
		assert.deepEqual(targets(report, "spark-native-presenters"), ["linux", "win"]);
		assert.deepEqual(targets(report, "spark-metal-presenters"), ["macos"]);
		for (const name of ["component_linux_test.cpp", "component_windows_test.cpp", "component_metal_test.mm"])
			assert.ok(report.testFiles.includes(native + name), name);
	}
});

test("native pixel checks distinguish platform includes and retain both consumers of a shared header", () => {
	const native = src + "hop/native/";
	const runner = native + "test-presenters.mjs";
	const shaders = "package/scripts/stage-spark-shaders.mjs";
	const wgsl = src + "ui-core/src/render/ui.wgsl";
	const files = ["component_linux_test.cpp", "component_windows_test.cpp", "component_linux_gl.h",
		"component_linux.cpp", "component_windows.cpp", "component_windows_frame.h", "bitmap.h"];
	const tree = trackedFiles(shaders, wgsl, runner, ...files.map(name => native + name));
	const suite = "spark-native-presenters";
	for (const name of files) {
		const r = analyze(tree, tree, [native + name]);
		const hosts = name === "bitmap.h" ? ["linux", "win"] : [name.startsWith("component_linux") ? "linux" : "win"];
		assert.deepEqual(targets(r, suite), hosts, name);
		for (const platform of hosts) {
			const fixture = native + (platform === "win" ? "component_windows_test.cpp" : "component_linux_test.cpp");
			const reason = r.recommendations.find(s => s.suite === suite && s.platform === platform);
			assert.deepEqual(reason.chain.slice(-2), [fixture, runner]);
			assert.ok(r.testFiles.includes(fixture) && r.testFiles.includes(runner));
		}
	}
	const absent = { ...tree, files: new Map(tree.files), revision: "older" };
	absent.files.delete(runner);
	for (const input of [wgsl, shaders, native + "bitmap.h", runner]) {
		assert.deepEqual(targets(analyze(absent, absent, [input]), suite), []);
		const r = analyze(absent, tree, [input]);
		assert.deepEqual(targets(r, suite), ["linux", "win"]);
		assert.ok(r.recommendations.filter(s => s.suite === suite).every(s => s.revision === tree.revision));
	}
});

test("the Linux host follows the registered picker, its storage grants, and every listed Zig module", () => {
	const native = src + "hop/native/";
	const runner = native + "test-linux.sh";
	const modules = ["timers", "launch", "lifecycle", "windows", "display_commands",
		"appearance", "power", "clipboard", "images", "save_as", "file_drag",
		"sessions", "storage", "system", "updates", "insights", "sidecars",
		"views", "notifications", "trays"].map(name => native + name + ".zig");
	const tree = trackedFiles(runner, ...modules);
	for (const file of modules) {
		const selection = analyze(tree, tree, [file]);
		const host = selection.recommendations.find(r => r.suite === "spark-host");
		assert.deepEqual(host?.chain, [file, runner], file);
	}
});

test("the Linux Spark host follows nested application and RPC probes only when launched", () => {
	const native = src + "hop/native/";
	const host = native + "test-linux.sh";
	const app = native + "test-applications.sh";
	const rpc = native + "test-rpc.mjs";
	const unit = native + "applications_test.cpp";
	const header = native + "applications.h";
	const bridge = native + "rpc.js";
	const current = trackedFiles(host, app, rpc);
	current.files.set(header, "");
	current.files.set(unit, '#include "applications.h"');
	current.files.set(bridge, "");
	current.files.set("unrelated/rpc.js", "");
	const old = { revision: "before", files: new Map([...current.files, [host, "# no application or RPC command"]]) };
	for (const chain of [[header, unit, app, host], [bridge, rpc, host]]) {
		for (const [base, head] of [[old, current], [current, old]]) {
			const result = analyze(base, head, [chain[0]]);
			const probe = result.recommendations.find(r => r.suite === "spark-host");
			assert.deepEqual(probe?.chain, chain);
			assert.equal(probe.revision, current.revision);
			assert.equal(probe.platform, "linux");
			assert.ok(result.testFiles.includes(host));
		}
	}
	assert.deepEqual(targets(analyze(old, current, ["unrelated/rpc.js"]), "spark-host"), []);
	const headerFile = native + "software.h";
	const unitFile = native + "software_test.cpp";
	const before = { revision: "manual", files: new Map([[headerFile, ""], [unitFile, '#include "software.h"'],
		[host, "# c++ software_test.cpp"]]) };
	const after = { revision: "registered", files: new Map([...before.files, [host, 'c++ -std=c++17 software_test.cpp -o "$work/software"']]) };
	const software = analyze(before, after, [headerFile]).recommendations.find(r => r.suite === "spark-host");
	assert.equal(software.revision, "registered");
	assert.deepEqual(software.chain, [headerFile, unitFile, host]);
});

test("Linux Spark follows native HTTP, AOT string and sidecar contract checks only when registered", () => {
	const native = src + "hop/native/";
	const host = native + "test-linux.sh";
	const network = native + "network.zig";
	const vm = native + "aot/component_vm.zig";
	const guest = native + "aot/guest.zig";
	const sidecars = native + "test-sidecars.mjs";
	const contract = native + "test-sidecars.test.mjs";
	const current = trackedFiles(host, network, vm, guest, sidecars, contract);
	const old = { revision: "manual", files: new Map(current.files).set(host,
		"# zig test network.zig\n# zig test aot/component_vm.zig\n# node --test test-sidecars.test.mjs") };
	for (const chain of [[network, host], [vm, host], [guest, vm, host], [contract, host], [sidecars, contract, host]]) {
		const input = chain[0];
		assert.deepEqual(targets(analyze(old, old, [input]), "spark-host"), [], input);
		for (const [base, head] of [[old, current], [current, old]]) {
			const result = analyze(base, head, [input]);
			assert.deepEqual(targets(result, "spark-host"), ["linux"], input);
			const probe = result.recommendations.find(r => r.suite === "spark-host");
			assert.equal(probe.revision, current.revision);
			assert.deepEqual(probe.chain, chain);
			assert.ok(result.testFiles.includes(host));
		}
	}
});

test("the Spark Host dispatch selects the real compiled AOT bridge only where registered", () => {
	const aot = src + "hop/native/aot/";
	const runner = aot + "test-bridge.mjs";
	const workflow = ".github/workflows/spark-host.yml";
	const inputs = ["compile.mjs", "bridge.c", "guest.zig", "bridge-test.zig", "component_vm.zig"].map(name => aot + name);
	const current = trackedFiles(workflow, runner, ...inputs);
	current.files.set("other/compile.mjs", "");
	const old = { ...current, revision: "before-bridge", files: new Map(current.files).set(workflow, "# run: node " + runner) };
	for (const input of inputs) {
		assert.deepEqual(targets(analyze(old, old, [input]), "spark-host"), [], input);
		for (const [base, head] of [[old, current], [current, old]]) {
			const result = analyze(base, head, [input]);
			assert.deepEqual(targets(result, "spark-host"), ["linux"], input);
			assert.equal(result.recommendations.find(item => item.suite === "spark-host").chain.at(-1), runner);
			assert.ok(result.testFiles.includes(runner));
		}
	}
	assert.deepEqual(targets(analyze(old, current, ["other/compile.mjs"]), "spark-host"), []);
});

test("Linux CPU ray and offline compiler checks follow actual host commands on either revision", () => {
	const native = src + "hop/native/";
	const host = native + "test-linux.sh";
	const ray = native + "ray/test_batch.cpp";
	const bvh = native + "ray/bvh.cpp";
	const header = native + "ray/bvh.h";
	const aot = native + "aot/compile.test.mjs";
	const compiler = native + "aot/compile.mjs";
	const guest = native + "fixture/component-vm/fixture.wasm";
	const source = native + "fixture/component-vm/fixture.ts";
	const current = trackedFiles(host, ray, bvh, header, aot, compiler, source);
	current.files.set("other/compile.mjs", "");
	current.inputPaths = new Set([guest]);
	const script = current.files.get(host);
	assert.match(script, /-DTHUNDER_CPU_ONLY -UNDEBUG ray\/bvh\.cpp ray\/test_batch\.cpp/);
	assert.match(script, /"\$work\/ray-batch" 1\n/);
	assert.match(script, /DASH_RELEASE_OFFLINE=1 SPARK_AOT_CROSS=0 node --test aot\/compile\.test\.mjs/);
	const old = { ...current, revision: "manual", files: new Map(current.files).set(host,
		"# c++ ray/bvh.cpp ray/test_batch.cpp\n# node --test aot/compile.test.mjs") };
	for (const input of [ray, bvh, header, compiler, aot, guest, source]) {
		assert.deepEqual(targets(analyze(old, old, [input]), "spark-host"), [], input);
		for (const [base, head] of [[old, current], [current, old]]) {
			const result = analyze(base, head, [input]);
			assert.deepEqual(targets(result, "spark-host"), ["linux"], input);
			const probe = result.recommendations.find(r => r.suite === "spark-host");
			assert.equal(probe.revision, current.revision);
			assert.ok(result.testFiles.includes(host));
			assert.ok(result.testFiles.includes([ray, bvh, header].includes(input) ? ray : aot));
			if (input === source) assert.deepEqual(probe.chain, [source, guest, aot, host]);
			if (input === compiler) assert.deepEqual(probe.chain, [compiler, aot, host]);
		}
	}
	assert.deepEqual(targets(analyze(old, current, ["other/compile.mjs"]), "spark-host"), []);
});

test("CEF retention analysis reaches the isolated check only through its synthetic unittest", () => {
	const folder = src + "native/linux/tests/";
	const probe = folder + "cef_output_retention.py";
	const unit = folder + "test_cef_output_retention.py";
	const runner = folder + "verify_cef_isolated.sh";
	const current = trackedFiles(probe, unit, runner);
	const old = { revision: "manual", files: new Map(current.files).set(runner, "# python3 -B -m unittest -q test_cef_output_retention") };
	for (const input of [probe, unit]) {
		assert.deepEqual(targets(analyze(old, old, [input]), "cef-isolated"), []);
		for (const [base, head] of [[old, current], [current, old]]) {
			const result = analyze(base, head, [input]);
			assert.deepEqual(result.recommendations.map(r => r.suite), ["cef-isolated"]);
			const [hit] = result.recommendations;
			assert.equal(hit.platform, "linux");
			assert.equal(hit.revision, current.revision);
			assert.deepEqual(hit.chain, input === probe ? [probe, unit, runner] : [unit, runner]);
			assert.ok(result.testFiles.includes(unit) && result.testFiles.includes(runner));
			assert.equal(result.requiredCoverage, "full");
		}
	}
});

test("the private WebKit download include selects only its Linux fixture and keeps fixture-only fallback", () => {
	const linux = src + "native/linux/";
	const stub = linux + "tests/fake-download/webkit2/webkit2.h";
	const probe = linux + "tests/webkit_download_session_test.cpp";
	const header = linux + "webkit_download_session.h";
	const shell = linux + "tests/run_webkit_output.sh";
	const workflow = ".github/workflows/spark-host.yml";
	const current = trackedFiles(stub, header, probe, shell, workflow);
	current.files.set(linux + "nativeWrapper.cpp", '#include "webkit_download_session.h"');
	assert.ok(analyze(current, current, [workflow]).testFiles.includes(shell));
	assert.match(current.files.get(header), /#include <webkit2\/webkit2.h>/);
	const old = { revision: "different-command", files: new Map(current.files).set(shell,
		"# c++ -Ifake-download webkit_download_session_test.cpp\nc++ -Ifake-download webkit_output_test.cpp\nc++ webkit_download_session_test.cpp") };
	assert.deepEqual(analyze(old, old, [stub]).recommendations, []);
	for (const [base, head] of [[old, current], [current, old], [current, current]]) {
		const result = analyze(base, head, [stub]);
		assert.deepEqual(result.recommendations.map(r => r.suite), ["spark-host"]);
		const [hit] = result.recommendations;
		assert.equal(hit.platform, "linux");
		assert.equal(hit.revision, current.revision);
		assert.deepEqual(hit.chain, [stub, probe, shell]);
		assert.ok(result.testFiles.includes(probe) && result.testFiles.includes(shell));
		assert.ok(result.fallback.includes("Fixture-only coverage: " + stub));
		assert.equal(result.requiredCoverage, "full");
	}
	const production = analyze(current, current, [header]);
	assert.deepEqual(targets(production, "spark-host"), ["linux"]);
	assert.deepEqual(targets(production, "test:vm"), ["linux"]);
});

test("the CEF partition program reaches test:unit only once the source contract compiles it", () => {
	const program = src + "native/shared/partition_context_test.cpp";
	const header = src + "native/shared/partition_context.h";
	const unit = src + "shared/partition-context.test.ts";
	const compiler = "package/scripts/native-cpp-harness.mjs";
	const active = trackedFiles(program, header, unit, compiler);
	const old = { revision: "source-only", files: new Map(active.files).set(unit, 'readFileSync(join(nativeRoot, "shared/partition_context.h"))') };
	assert.deepEqual(analyze(old, old, [program]).recommendations, []);
	assert.ok(analyze(old, old, [header]).testFiles.includes(unit));
	for (const [base, head] of [[old, active], [active, old]]) {
		for (const input of [program, compiler]) {
			const result = analyze(base, head, [input]);
			assert.deepEqual(targets(result, "test:unit"), ["linux", "macos", "win"]);
			const hit = result.recommendations.find(r => r.suite === "test:unit");
			assert.equal(hit.revision, active.revision);
			assert.deepEqual(hit.chain, [input, unit]);
			assert.ok(result.fallback.includes("No mapped suite: " + input));
		}
	}
});

test("WebKit partition checks follow generated mask filenames and focus follows its workflow registration", () => {
	const linux = src + "native/linux/";
	const script = "package/scripts/test-linux-webkit-partitions.mjs";
	const focus = linux + "tests/run_webkit_focus.sh";
	const workflow = ".github/workflows/spark-host.yml";
	const current = trackedFiles(script);
	for (const name of ["webkit_mask", "webkit_mask_region", "webkit_partition_context", "notifications", "webkit_focus"]) {
		current.files.set(linux + name + ".h", "");
		current.files.set(linux + "tests/" + name + "_test.cpp", '#include "../' + name + '.h"');
	}
	current.files.set(focus, 'c++ webkit_focus_test.cpp');
	current.files.set(workflow, "run: dbus-run-session -- bash " + focus);
	const old = { revision: "local", files: new Map([...current.files, [workflow, "# run: bash " + focus]]) };
	for (const name of ["webkit_mask", "webkit_mask_region", "webkit_partition_context", "notifications"]) {
		const header = linux + name + ".h";
		const result = analyze(old, current, [header]);
		for (const suite of ["test:linux-webkit-partitions", "spark-host", "test:unit", "test:vm"]) {
			assert.deepEqual(targets(result, suite), ["linux"], name + " " + suite);
		}
		assert.ok(result.testFiles.includes(script));
		assert.equal(result.requiredCoverage, "full");
		assert.ok(result.fallback.length);
	}
	const input = linux + "webkit_focus.h";
	assert.deepEqual(targets(analyze(old, old, [input]), "spark-host"), []);
	const registered = analyze(old, current, [input]);
	assert.deepEqual(targets(registered, "spark-host"), ["linux"]);
	assert.ok(registered.testFiles.includes(focus) && !registered.testFiles.includes(script));
});

test("the Linux host runs retained frame recovery and the SDK suite checks build-target arguments", () => {
	const native = src + "hop/native/";
	const device = native + "component_device.zig";
	const test = native + "component_device_test.zig";
	const host = native + "test-linux.sh";
	const build = native + "build-target.py";
	const args = native + "test-build-target.py";
	const tree = trackedFiles(device, test, host, build, native + "build.zig");
	for (const input of [device, test]) {
		const r = analyze(tree, tree, [input]);
		assert.deepEqual(targets(r, "spark-host"), ["linux"]);
		assert.deepEqual(r.recommendations.find(s => s.suite === "spark-host").chain.slice(-2), [test, host]);
	}
	tree.inputPaths = new Set([native + "build.zig.zon", native + "zwasm-hop-jit.patch", src + "hop/probe/windows-arm64.patch"]);
	const added = { ...tree, files: new Map(tree.files).set(args, ""), revision: "with-python-probe" };
	for (const input of [native + "build.zig", build, args, ...tree.inputPaths]) {
		const r = analyze(tree, added, [input]);
		assert.deepEqual(targets(r, "spark-sdk"), ["linux"]);
		const sdk = r.recommendations.find(s => s.suite === "spark-sdk");
		assert.equal(sdk.revision, added.revision);
		assert.equal(sdk.chain.at(-1), args);
		if (input === args) continue;
		assert.deepEqual(targets(r, "spark-native-build"), ["linux", "macos", "win"]);
		assert.ok(r.fallback.includes("Unknown, build or policy input: " + input));
	}
});

test("UI fixtures use the named Zig test module while only shipped fonts and panels reach browser checks", () => {
	const core = src + "ui-core/";
	const data = core + "testdata/";
	const module = data + "testdata.zig";
	const native = core + "src/component_parity_test.zig";
	const gpu = src + "browser/gpu-ui/components/";
	const panels = gpu + "panels.test.mjs";
	const editor = gpu + "editor-wasm.test.mjs";
	const kit = src + "browser/hop/build.mjs";
	const stage = "package/scripts/stage-spark-sdk.test.mjs";
	const roboto = data + "fonts/Roboto-Subset.ttf";
	const mono = gpu + "JetBrainsMono-Regular.ttf";
	const png = data + "images/g1.png";
	const old = { revision: "empty", files: new Map() };
	const current = trackedFiles(module, core + "build-browser.sh");
	current.inputPaths = new Set([roboto, mono, png, data + "fonts/LICENSE-Roboto.txt", gpu + "LICENSE-JetBrainsMono.txt"]);
	current.files.set(native, 'const data = @import("testdata");');
	current.files.set(core + "src/text/portable.zig", 'const data = @import("testdata");');
	current.files.set("package/scripts/stage-zig-sdk.mjs", "");
	current.files.set(panels, 'read("testdata/components/panels." + ext); read("testdata/fonts/Roboto-Subset.ttf"); load("ui.wasm")');
	current.files.set(editor, 'read("JetBrainsMono-Regular.ttf"); load("ui.wasm")');
	current.files.set(kit, "");
	current.files.set(stage, "");
	for (const ext of ["html", "css", "json"]) current.inputPaths.add(data + "components/panels." + ext);
	for (const input of current.inputPaths) {
		const result = analyze(old, current, [input]);
		assert.ok(result.fallback.length, input);
		assert.equal(result.requiredCoverage, "full");
		const browserData = input.startsWith(data + "components/");
		assert.equal(result.testFiles.includes(panels), browserData || input === roboto, input);
		assert.equal(result.testFiles.includes(editor), input === mono, input);
		assert.equal(result.testFiles.includes(stage), !browserData && input !== png, input);
		if (browserData || input === png) {
			assert.ok(result.testFiles.includes(native), input);
			assert.deepEqual(targets(result, "spark-native-build"), [], input);
			assert.deepEqual(targets(result, "ui-core"), ["linux", "macos", "win"], input);
		}
	}
	const image = analyze(current, old, [png]);
	assert.deepEqual(image.recommendations.find(s => s.suite === "ui-core")?.chain, [png, module, native]);
	assert.deepEqual(targets(image, "spark-sdk"), []);
});

test("Studio styles reach the portable test before and after the template preflight is registered", () => {
	const runner = "templates/test-hop.mjs";
	const manifest = "templates/template-manifests.test.ts";
	const generator = "templates/studio-styles.mjs";
	const shared = src + "ui-core/src/components/electrobun.css";
	const starter = "templates/spark-ui-kitchen-sink/";
	const style = starter + "style.css";
	const layout = src + "browser/gpu-ui/components/layout.test.mjs";
	const old = trackedFiles(runner, layout, starter + "main.ts", starter + "electrobun.config.ts", "package/scripts/perf/app/studio.py");
	old.inputPaths = new Set([shared, style, starter + "view.html", "templates/spark-clouds/style.css"]);
	const current = { ...old, revision: "preflight", files: new Map([...old.files,
		[generator, 'const source = new URL("../' + shared + '", import.meta.url);\n' +
			'const target = new URL("./spark-ui-kitchen-sink/style.css", import.meta.url);\nwriteFileSync(target, next);'],
		[manifest, 'import { checkStudioStyles } from "./studio-styles.mjs"; checkStudioStyles();'],
	]) };
	for (const input of [shared, style, generator, starter + "main.ts", starter + "view.html", starter + "electrobun.config.ts"]) {
		const result = analyze(current, current, [input]);
		assert.deepEqual(targets(result, "test:templates"), ["linux", "macos", "win"], input);
		assert.deepEqual(targets(result, "spark-bindings"), ["linux"], input);
		const chain = result.recommendations.find(r => r.suite === "spark-bindings").chain;
		assert.deepEqual(chain, input === generator ? [input, style, runner] : [input, runner]);
		assert.deepEqual(targets(result, "spark-templates"), ["linux"]);
		assert.deepEqual(result.recommendations.find(r => r.suite === "spark-templates").chain, chain);
		assert.equal(result.testFiles.includes(layout), input === shared, input);
		if ([shared, style, generator].includes(input)) assert.ok(result.testFiles.includes(manifest), input);
	}
	for (const input of [shared, style]) {
		const result = analyze(old, old, [input]);
		assert.ok(result.testFiles.includes(runner));
		assert.ok(!result.testFiles.includes(manifest));
		assert.ok(result.fallback.length);
		assert.equal(result.requiredCoverage, "full");
	}
	assert.deepEqual(targets(analyze(old, current, [style]), "spark-studio"), ["macos"]);
	assert.deepEqual(targets(analyze(old, current, [shared]), "spark-sdk"), ["linux"]);
	assert.deepEqual(targets(analyze(current, current, ["templates/spark-clouds/style.css"]), "spark-bindings"), []);
	const checkOnly = { ...current, revision: "checks", files: new Map(current.files) };
	checkOnly.files.set(generator, 'export function checkStudioStyles() {}');
	assert.deepEqual(targets(analyze(checkOnly, checkOnly, [generator]), "spark-bindings"), []);
	const deleted = analyze(current, checkOnly, [generator]);
	assert.equal(deleted.recommendations.find(r => r.suite === "spark-bindings").revision, current.revision);
});

test("the Studio kit follows the embedded component stylesheet, staged browser assets and compiler install", () => {
	const runner = "templates/test-hop.mjs";
	const studio = "kitchen/scripts/component-studio.mjs";
	const core = src + "ui-core/";
	const shared = core + "src/components/electrobun.css";
	const ui = core + "src/ui.zig";
	const entry = core + "src/browser.zig";
	const roboto = core + "testdata/fonts/Roboto-Subset.ttf";
	const mono = src + "browser/gpu-ui/components/JetBrainsMono-Regular.ttf";
	const compiler = src + "browser/hop/compiler.js";
	const pins = ["package.json", "package-lock.json"].map(file => src + "browser/hop/" + file);
	const tree = trackedFiles(runner, studio, ui, entry, compiler);
	tree.inputPaths = new Set([roboto, mono, shared, ...pins]);
	// Isolate the embedded stylesheet path from the independent prefix check.
	tree.files.set(runner, 'import { compile } from "../package/src/browser/hop/compiler.js";\n' +
		'const {checkStudio} = await import("../kitchen/scripts/component-studio.mjs");');
	for (const chain of [[shared, ui, entry, "@ui.wasm", studio, runner], [entry, "@ui.wasm", studio, runner],
		[roboto, studio, runner], ...pins.map(pin => [pin, compiler, runner])]) {
		const result = analyze(tree, tree, [chain[0]]);
		assert.deepEqual(targets(result, "spark-bindings"), ["linux"]);
		assert.deepEqual(result.recommendations.find(r => r.suite === "spark-bindings").chain, chain);
	}
	assert.deepEqual(targets(analyze(tree, tree, [mono]), "spark-bindings"), []);
});

test("UI workflow links the browser Wasm output, surface entry point and individual input probes", () => {
	const hop = src + "browser/hop/";
	const components = src + "browser/gpu-ui/components/";
	const workflow = ".github/workflows/ui-core.yml";
	const window = hop + "test-window.mjs";
	const stream = hop + "test-accessibility-stream.mjs";
	const accessibility = hop + "test-accessibility.mjs";
	const surface = components + "surface.js";
	const entry = src + "ui-core/src/browser.zig";
	const panels = components + "panels.test.mjs";
	const old = { revision: "local", files: new Map([
		[entry, ""], [panels, 'load("ui.wasm")'], [surface, ""], ["unrelated/surface.js", ""],
		[window, 'entryPoints: [new URL("../gpu-ui/components/surface.js", import.meta.url)]; read("ui.wasm")'],
		[stream, 'import "./accessibility.js"'], [hop + "accessibility.js", ""],
		[accessibility, 'entryPoints: ["runtime.js"]; load("ui.wasm")'], [hop + "runtime.js", ""],
		[workflow, "  run: |\n    (cd ../browser/hop && node test-accessibility.mjs)"],
	]) };
	const current = { revision: "CI", files: new Map([...old.files,
		[workflow, "  run: |\n    cd ../browser/hop\n    node test-accessibility-stream.mjs\n    node test-accessibility.mjs\n    node test-window.mjs"],
	]) };
	const built = analyze(old, current, [entry]);
	for (const file of [panels, window, accessibility]) assert.ok(built.testFiles.includes(file), file);
	const selected = analyze(old, current, [workflow]);
	for (const file of [window, stream, accessibility]) assert.ok(selected.testFiles.includes(file), file);
	assert.ok(analyze(old, current, [surface]).testFiles.includes(window));
	assert.ok(!analyze(old, current, ["unrelated/surface.js"]).testFiles.includes(window));
	assert.ok(analyze(old, current, [hop + "accessibility.js"]).testFiles.includes(stream));
	assert.deepEqual(targets(analyze(old, current, [window]), "ui-core"), ["linux"]);
	assert.deepEqual(targets(analyze(old, old, [workflow]), "ui-core"), ["linux", "macos", "win"]);
});

test("the Linux GPU UI root glob is separate from the release component checks", () => {
	const workflow = ".github/workflows/ui-core.yml";
	const gpu = src + "browser/gpu-ui/";
	const tests = ["cursor", "fonts", "overlays", "system-glyphs"].map(name => gpu + name + ".test.mjs");
	const component = gpu + "components/surface-motion.test.mjs";
	const current = trackedFiles(workflow, component, ...tests);
	current.files.set(gpu + "nested/other.test.mjs", "");
	const old = { revision: "components", files: new Map(current.files).set(workflow,
		"  run: |\n    node --test ../browser/gpu-ui/components/*.test.mjs # ../browser/gpu-ui/*.test.mjs") };
	assert.deepEqual(analyze(current, current, [workflow]).testFiles, tests);
	assert.ok(!analyze(old, old, [workflow]).testFiles.some(file => tests.includes(file)));
	assert.deepEqual(targets(analyze(current, current, [component]), "spark-sdk"), ["linux"]);
	for (const file of tests) {
		assert.deepEqual(analyze(old, old, [file]).recommendations, []);
		for (const [base, head] of [[old, current], [current, old]]) {
			const r = analyze(base, head, [file]);
			assert.deepEqual(r.recommendations, [{ suite: "ui-core", platform: "linux", revision: current.revision, chain: [file] }]);
			assert.ok(r.fallback.length);
			assert.equal(r.advisoryOnly, true);
			assert.equal(r.requiredCoverage, "full");
		}
	}
});

test("GPU UI probes follow the Wasm and font reads and resolve the correct surface adapter", () => {
	const gpu = src + "browser/gpu-ui/";
	const [cursor, fonts, glyphs] = ["cursor", "fonts", "system-glyphs"].map(name => gpu + name + ".test.mjs");
	const mono = gpu + "components/JetBrainsMono-Regular.ttf";
	const roboto = src + "ui-core/testdata/fonts/Roboto-Subset.ttf";
	const entry = src + "ui-core/src/browser.zig";
	const surface = gpu + "surface.js";
	const tree = trackedFiles(".github/workflows/ui-core.yml", cursor, fonts, glyphs, gpu + "overlays.test.mjs");
	tree.inputPaths = new Set([mono, roboto]);
	for (const file of [entry, surface, gpu + "components/surface.js", "unrelated/surface.js"]) tree.files.set(file, "");
	for (const input of [entry, mono, surface]) {
		assert.deepEqual(analyze(tree, tree, [input]).testFiles, [cursor, fonts, glyphs], input);
	}
	for (const input of [gpu + "components/surface.js", "unrelated/surface.js"]) {
		assert.deepEqual(analyze(tree, tree, [input]).testFiles, [], input);
	}
	const font = analyze(tree, tree, [roboto]);
	assert.deepEqual(font.testFiles, [glyphs]);
	assert.deepEqual(targets(font, "ui-core"), ["linux"]);
	assert.deepEqual(font.recommendations.find(r => r.suite === "ui-core").chain, [roboto, glyphs]);
	tree.files.set(glyphs, 'import { systemGlyphs } from "./system-glyphs.js"; const kit = process.env.SPARK_BROWSER_OUT;');
	assert.deepEqual(analyze(tree, tree, [roboto]).testFiles, []);
	for (const input of [entry, mono, surface]) assert.deepEqual(analyze(tree, tree, [input]).testFiles, [cursor, fonts]);
});

test("the staged Roboto font reaches the window probe, with Linux coverage only after workflow registration", () => {
	const workflow = ".github/workflows/ui-core.yml";
	const window = src + "browser/hop/test-window.mjs";
	const font = src + "ui-core/testdata/fonts/Roboto-Subset.ttf";
	const current = trackedFiles(window, workflow);
	current.inputPaths = new Set([font]);
	const old = { ...current, revision: "standalone", files: new Map(current.files).set(workflow, "# node test-window.mjs") };
	for (const input of [window, font]) {
		assert.deepEqual(targets(analyze(old, old, [input]), "ui-core"), []);
		for (const [base, head] of [[current, old], [old, current]]) {
			const result = analyze(base, head, [input]);
			assert.deepEqual(targets(result, "ui-core"), ["linux"]);
			const hit = result.recommendations.find(r => r.suite === "ui-core");
			assert.equal(hit.revision, current.revision);
			assert.deepEqual(hit.chain, input === font ? [font, window] : [window]);
			assert.ok(result.fallback.includes("No mapped suite: " + input));
		}
	}
});

test("browser WGSL feeds the Linux Vulkan include and packaged scene only where the generator runs", () => {
	const hop = src + "hop/native/";
	const generator = hop + "spirv.py";
	const build = hop + "build-target.py";
	const header = hop + "vulkan_backend.h";
	const platform = hop + "platform.cpp";
	const scene = hop + "fixture/scene/check.sh";
	const inputs = ["thunder.js", "indexed-renderer.js"].map(file => src + "browser/hop/" + file);
	const before = trackedFiles(generator);
	for (const input of [...inputs, build, scene, "unrelated/thunder.js"]) before.files.set(input, "");
	before.files.set(header, '#include "shader.inc"');
	before.files.set(platform, '#include "vulkan_backend.h"');
	const after = { revision: "linux", files: new Map([...before.files, [build, 'run(sys.executable, "spirv.py", dest)']]) };
	for (const [base, head] of [[before, after], [after, before]]) {
		for (const input of [...inputs, generator]) {
			const result = analyze(base, head, [input]);
			assert.deepEqual(targets(result, "spark-native-build"), ["linux"], input);
			const smoke = result.recommendations.find(s => s.suite === "spark-scene-idle");
			assert.equal(smoke?.revision, "linux");
			assert.deepEqual(smoke.chain, [...(input === generator ? [] : [input]), generator,
				"@linux/shader.inc", header, platform, scene]);
			assert.ok(result.testFiles.includes(scene));
			assert.equal(result.requiredCoverage, "full");
		}
	}
	assert.deepEqual(targets(analyze(after, after, ["unrelated/thunder.js"]), "spark-scene-idle"), []);
});

test("the portable shader producer follows staged and local Vulkan inputs without sharing scratch SDK filenames", () => {
	const native = src + "hop/native/";
	const scripts = "package/scripts/";
	const workflow = ".github/workflows/release.yml";
	const shader = native + "fixture/scene/shade.wgsl";
	const scene = native + "fixture/scene/check.sh";
	const builder = native + "spirv.py";
	const python = native + "test-spirv.py";
	const node = scripts + "stage-spark-shaders.test.mjs";
	const sdk = scripts + "stage-zig-sdk.test.mjs";
	const project = scripts + "stage-zig-sdk-fixture.mjs";
	const ui = src + "ui-core/src/render/ui.wgsl";
	const indexed = src + "browser/hop/indexed-renderer.js";
	const before = { revision: "local", files: new Map([
		[scene, ""], [workflow, ""], [builder, 'read("indexed-renderer.js")'], [indexed, ""],
		[ui, ""], [scripts + "stage-spark-shaders.mjs", ""], [scripts + "stage-zig-sdk.mjs", ""],
	]) };
	const current = { revision: "staged", files: new Map([...before.files,
		[scene, 'python3 "$src/../../spirv.py" --scene "$work"'], [shader, ""],
		[builder, 'read("indexed-renderer.js")\nread("fixture/scene/shade.wgsl")'], [python, "import spirv"],
		[project, 'import "./stage-zig-sdk.mjs"'], [sdk, 'import "./stage-zig-sdk-fixture.mjs"; write("guest.zig")'],
		[node, 'import "./stage-zig-sdk-fixture.mjs"; import "./stage-spark-shaders.mjs"; write("main.zig"); write("build.zig")'],
		[workflow, 'run: |\n  ELECTROBUN_SPARK_SPIRV="$dir" python3 -B src/hop/native/test-spirv.py\n  node --test scripts/stage-spark-shaders.test.mjs'],
		["other/main.zig", ""], ["other/build.zig", ""], ["other/guest.zig", ""],
	]) };
	for (const input of [workflow, shader, builder, python, indexed, ui, project, node]) {
		const result = analyze(before, current, [input]);
		assert.deepEqual(targets(result, "spark-shader-generation"), ["linux"], input);
		assert.equal(result.recommendations.find(s => s.suite === "spark-shader-generation").revision, "staged");
		assert.equal(result.requiredCoverage, "full");
	}
	const shade = analyze(before, current, [shader]);
	assert.ok(shade.testFiles.includes(python) && shade.testFiles.includes(scene));
	assert.deepEqual(targets(shade, "spark-native-build"), []);
	const runtime = analyze(before, current, [project]);
	assert.ok(runtime.testFiles.includes(node) && runtime.testFiles.includes(sdk));
	const scratch = analyze(before, current, ["other/main.zig", "other/build.zig", "other/guest.zig"]);
	assert.ok(!scratch.testFiles.includes(node) && !scratch.testFiles.includes(sdk));
});

test("the staged component VM test follows its checked-in guest and Zig imports without reading binary fixtures", () => {
	const native = src + "hop/native/";
	const sdk = "package/scripts/stage-zig-sdk.test.mjs";
	const testRoot = native + "component_vm_test.zig";
	const source = native + "fixture/component-vm/fixture.ts";
	const wasm = native + "fixture/component-vm/fixture.wasm";
	const vm = native + "component_vm.zig";
	const old = { revision: "old", inputPaths: new Set([wasm]), files: new Map([
		[vm, ""], [source, ""], [testRoot, 'const vm = @import("component_vm.zig"); const fixture = @embedFile("fixture/component-vm/fixture.wasm");'],
		[sdk, ""], ["unrelated/component_vm_test.zig", ""],
	]) };
	const current = { ...old, revision: "staged", files: new Map([...old.files,
		[sdk, 'copy("component_vm_test.zig")'],
	]) };
	for (const input of [source, wasm, vm, testRoot]) {
		const result = analyze(old, current, [input]);
		const probe = result.recommendations.find(s => s.suite === "spark-sdk");
		assert.equal(probe?.revision, "staged", input);
		assert.equal(probe.platform, "linux");
		assert.ok(result.testFiles.includes(testRoot) && result.testFiles.includes(sdk));
		if (input === wasm) assert.deepEqual(probe.chain, [wasm, testRoot, sdk]);
	}
	assert.deepEqual(targets(analyze(old, current, ["unrelated/component_vm_test.zig"]), "spark-sdk"), []);
	const projected = { ...old, revision: "projected", files: new Map([...old.files,
		[sdk, 'cpSync(join(host, "fixture/component-vm/fixture.wasm"), out)'],
	]) };
	const probe = analyze(projected, current, [source]).recommendations.find(s => s.suite === "spark-sdk");
	assert.equal(probe.revision, "projected");
	assert.deepEqual(probe.chain, [source, wasm, sdk]);
});

test("ray inputs reach the shared native build only after the Linux producer translates them", () => {
	const stage = "package/scripts/stage-spark-shaders.mjs";
	const inputs = ["compile.py", "query.wgsl"].map(name => src + "hop/native/ray/" + name);
	const tree = trackedFiles(stage, ...inputs);
	const earlier = { ...tree, files: new Map(tree.files).set(stage, "export function generateSparkShaders() {}") };
	for (const input of inputs) {
		assert.deepEqual(targets(analyze(earlier, earlier, [input]), "spark-native-build"), []);
		const result = analyze(tree, tree, [input]);
		assert.deepEqual(targets(result, "spark-native-build"), ["linux", "macos", "win"]);
		assert.deepEqual(result.recommendations.find(r => r.suite === "spark-native-build").chain, [input, stage]);
	}
});

test("the Spark Kitchen command reaches nested ray translation, scene fixtures, sockets and the compiled guest", () => {
	const kitchen = "scripts/test-spark-kitchen.mjs";
	const rays = "scripts/test-spark-rays.mjs";
	const native = src + "hop/native/";
	const compile = "kitchen/src/spark/compile.mjs";
	const tree = trackedFiles(kitchen, rays, compile, "kitchen/src/spark/ray-check.ts", "kitchen/src/spark/scenes-check.ts",
		"kitchen/src/spark/scene.ts", native + "ray/compile.py", native + "ray/query.wgsl", native + "test-sockets.mjs",
		native + "sockets.zig", native + "socket_wait_test.zig", native + "test-linux.sh");
	tree.inputPaths = new Set(["kitchen/src/spark/icon.png"]);
	for (const input of [rays, native + "ray/compile.py", native + "ray/query.wgsl", "kitchen/src/spark/ray-check.ts",
		"kitchen/src/spark/scenes-check.ts", "kitchen/src/spark/scene.ts", "kitchen/src/spark/icon.png"]) {
		const r = analyze(tree, tree, [input]);
		assert.ok(r.testFiles.includes(kitchen), input);
		assert.deepEqual(targets(r, "spark-kitchen"), ["linux", "macos", "win"]);
		if (input.startsWith("kitchen/")) assert.ok(r.fallback.length);
	}
	const rayChange = analyze(tree, tree, ["kitchen/src/spark/ray-check.ts"]);
	assert.deepEqual(rayChange.recommendations.find(r => r.suite === "spark-kitchen").chain,
		["kitchen/src/spark/ray-check.ts", rays, kitchen]);
	const sockets = analyze(tree, tree, [native + "sockets.zig"]);
	assert.deepEqual(targets(sockets, "spark-sockets"), ["linux", "macos", "win"]);
	assert.deepEqual(targets(sockets, "spark-host"), ["linux"]);
	const wait = analyze(tree, tree, [native + "socket_wait_test.zig"]);
	assert.deepEqual(targets(wait, "spark-sockets"), ["linux", "macos", "win"]);
	assert.deepEqual(targets(wait, "spark-host"), ["linux"]);
});

test("scratch filenames never link an unrelated application to packaged Spark checks", () => {
	const inputs = ["kitchen/src/zig/main.zig", src + "launcher/main.ts", "kitchen/src/spark/compile.mjs"];
	const tree = trackedFiles(...inputs, "scripts/test-spark-kitchen.mjs", src + "hop/native/test-sidecars.mjs",
		"package/scripts/stage-zig-sdk.test.mjs", "package/scripts/stage-spark-sdk.test.mjs", "package/scripts/spark-bundle.test.mjs");
	for (const input of inputs) {
		const r = analyze(tree, tree, [input]);
		assert.deepEqual(targets(r, "spark-sdk"), []);
		assert.deepEqual(targets(r, "spark-sidecars"), []);
		assert.equal(targets(r, "spark-kitchen").length, input.endsWith("compile.mjs") ? 3 : 0);
		assert.ok(r.fallback.length);
	}
});

test("Windows launcher identity and unattended installation track their compiled executables", () => {
	const identity = "launcher/windows_process_identity.zig";
	const launcher = check(identity, sources(identity, "launcher/main.zig", "launcher/windows_process_identity.integration.test.mjs"));
	assert.deepEqual(targets(launcher, "test:windows-launcher-identity"), ["win"]);
	const installer = "extractor/headless_installer.zig";
	const headless = check(installer, sources(installer, "extractor/headless-installer.integration.test.mjs"));
	assert.deepEqual(targets(headless, "headless-installer"), ["linux", "macos", "win"]);
	for (const r of [launcher, headless]) assert.ok(r.fallback.length);
});

test("updater fixtures reach the staged app and its compiled witness only on the consuming revision", () => {
	const runner = "package/scripts/test-updater-lifecycle.mjs";
	const app = "package/test-apps/updater-lifecycle/";
	const config = app + "electrobun.config.ts";
	const entry = app + "src/bun/index.ts";
	const live = app + "src/live-helper.ts";
	const witness = app + "src/witness.c";
	const other = src + "hop/native/fixture/sidecar/witness.c";
	const active = trackedFiles("package/scripts/updater-lifecycle-fixture.mjs", config, app + "src/control.ts");
	for (const file of [live, witness, other]) active.files.set(file, "");
	const select = "const fixtureTemplate = updaterLifecycleFixturePath(packageRoot, backend);";
	active.files.set(runner, select + '\nawait run(zig, ["cc", "-Os", "witness.c", "-o", output], { cwd: join(projectRoot, "src") });');
	active.files.set(entry, 'import { control } from "../control";\nimport { checkLiveHelper } from "../live-helper";');
	for (const chain of [[config, runner], [entry, config, runner], [app + "src/control.ts", entry, config, runner],
		[live, entry, config, runner], [witness, runner]]) {
		const report = analyze(active, active, [chain[0]]);
		assert.deepEqual(targets(report, "test:updater-lifecycle"), ["linux", "macos", "win"]);
		assert.deepEqual(targets(report, "test:windows-signing"), ["win"]);
		assert.deepEqual(report.recommendations.find(r => r.suite === "test:updater-lifecycle").chain, chain);
		assert.ok(report.fallback.length);
	}
	assert.deepEqual(targets(analyze(active, active, [other]), "test:updater-lifecycle"), []);
	const retired = { revision: "retired", files: new Map(active.files) };
	retired.files.set(runner, select);
	retired.files.set(config, 'export default { entrypoint: "src/other.ts" };');
	for (const input of [live, witness]) {
		assert.deepEqual(targets(analyze(retired, retired, [input]), "test:updater-lifecycle"), []);
		const removed = analyze(active, retired, [input]);
		assert.equal(removed.recommendations.find(r => r.suite === "test:updater-lifecycle").revision, active.revision);
	}
});

test("the Windows updater blocker payload reaches only the tests which open handles", () => {
	const stem = "package/scripts/updater-lifecycle-windows-blocker";
	const script = stem + ".ps1";
	const helper = stem + ".mjs";
	const unit = stem + ".test.mjs";
	const runner = "package/scripts/test-updater-lifecycle.mjs";
	const active = trackedFiles(helper, runner, unit, "package/scripts/updater-lifecycle-fixture.test.mjs");
	active.inputPaths = new Set([script]);
	const result = analyze(active, active, [script]);
	for (const [suite, file] of [["test:updater-unit", unit], ["test:updater-lifecycle", runner], ["test:windows-signing", runner]]) {
		assert.deepEqual(targets(result, suite), ["win"]);
		assert.deepEqual(result.recommendations.find(r => r.suite === suite).chain, [script, helper, file]);
	}
	for (const suite of ["test:vm", "architecture-checks"]) {
		assert.deepEqual(targets(result, suite), ["win"]);
		assert.deepEqual(result.recommendations.find(r => r.suite === suite).chain, [script, helper, unit]);
	}
	assert.ok(result.recommendations.every(r => r.platform === "win"));
	assert.deepEqual(result.testFiles, [runner, unit]);
	assert.ok(result.fallback.length);
	const portable = { ...active, revision: "portable", files: new Map(active.files) };
	portable.files.set(runner, 'import { markWindowsRecoveryRequests } from "./updater-lifecycle-windows-blocker.mjs";');
	const unitOnly = analyze(portable, portable, [script]);
	assert.deepEqual(unitOnly.testFiles, [unit]);
	assert.deepEqual(targets(unitOnly, "test:windows-signing"), []);
	portable.files.set(helper, "export function markWindowsRecoveryRequests() {}");
	assert.deepEqual(analyze(portable, portable, [script]).recommendations, []);
	assert.deepEqual(targets(analyze(active, portable, [script]), "test:updater-unit"), ["win"]);
});

test("Windows signing helpers reach the signed updater and keep the opt-in certificate test separate", () => {
	const scripts = "package/scripts/";
	const helper = scripts + "windows-signing-test.mjs";
	const signer = scripts + "windows-signing-test.test.mjs";
	const batches = scripts + "windows-signing-batches.test.mjs";
	const lifecycle = scripts + "test-updater-lifecycle.mjs";
	const fixture = scripts + "updater-lifecycle-fixture.test.mjs";
	const contract = scripts + "windows-release-validation.test.mjs";
	const tree = trackedFiles(helper, signer, lifecycle, fixture, contract);
	tree.files.set(batches, 'import { verifyWindowsSigningGroups } from "./windows-signing-test.mjs";');
	const r = analyze(tree, tree, [helper]);
	for (const test of [contract, signer, batches, lifecycle, fixture]) assert.ok(r.testFiles.includes(test), test);
	for (const suite of ["test:windows-release-contract", "windows-signing-certificates", "test:windows-signing"]) {
		assert.deepEqual(targets(r, suite), ["win"]);
	}
	for (const suite of ["test:updater-unit", "test:managed-services", "test:updater-lifecycle", "test:vm",
		"architecture-checks", "test:version-bump"]) {
		assert.deepEqual(targets(r, suite), ["linux", "macos", "win"], suite);
	}
	const runtime = analyze(tree, tree, [lifecycle]);
	assert.deepEqual(runtime.recommendations.find(s => s.suite === "test:managed-services").chain, [lifecycle, fixture]);
	assert.deepEqual(targets(runtime, "windows-signing-certificates"), []);
	for (const [input, task] of [[signer, "windows-signing-certificates"], [batches, "test:windows-release-contract"]]) {
		const result = analyze(tree, tree, [input]);
		assert.deepEqual(result.recommendations.map(s => s.suite), [task]);
		assert.ok(result.fallback.length);
	}
});

test("Core stress executable and inventory verifier reach the actual secondary architecture stage", () => {
	const executable = "package/scripts/core-synchronization-stress.zig";
	const runner = "package/scripts/core-synchronization-stress.mjs";
	const inventory = "package/scripts/core-architecture-coverage.mjs";
	const fixture = "package/scripts/core-architecture-coverage.test.mjs";
	const tree = trackedFiles(executable, runner, inventory, fixture);
	for (const input of [executable, runner, inventory]) {
		const result = analyze(tree, tree, [input]);
		for (const suite of ["test:core-synchronization", "architecture-checks", "test:vm", "dev:test"]) {
			assert.deepEqual(targets(result, suite), ["linux", "macos", "win"], input + " " + suite);
		}
		assert.ok(result.testFiles.includes(fixture));
		assert.ok(result.fallback.length);
	}
});

test("Windows Core staging follows the Linux producer, manifest and native comparison separately", () => {
	const scripts = "package/scripts/";
	const flow = ".github/workflows/windows-core-sync.yml";
	const producer = scripts + "build-windows-core-fixtures.mjs";
	const comparison = scripts + "compare-windows-core-fixtures.mjs";
	const contract = scripts + "windows-core-fixtures.test.mjs";
	const manifest = scripts + "windows-core-fixtures.mjs";
	const stress = scripts + "core-synchronization-stress.mjs";
	const sync = src + "core/synchronization.zig";
	const adapter = scripts + "core-synchronization-stress.zig";
	const coverage = scripts + "core-architecture-coverage.mjs";
	const tree = { revision: "staged", files: new Map([
		[producer, 'import "./core-synchronization-stress.mjs"'],
		[comparison, 'import "./windows-core-fixtures.mjs"'],
		[contract, 'import "./windows-core-fixtures.mjs"'],
		[stress, 'import "./windows-core-fixtures.mjs"'],
		[manifest, 'import "./core-architecture-coverage.mjs"'],
		[adapter, 'const sync = @import("core_synchronization");'],
		[coverage, ""], [sync, ""], [src + "core/main.zig", ""],
	]), inputPaths: new Set([flow, ".github/workflows/windows-native-harness.yml"]) };
	const old = { revision: "unstaged", files: new Map([[stress, ""], [adapter, ""], [sync, ""]]) };
	for (const [a, b] of [[old, tree], [tree, old]]) {
		for (const input of [flow, producer, manifest, sync, adapter, coverage, src + "core/main.zig"]) {
			const result = analyze(a, b, [input]);
			assert.deepEqual(targets(result, "windows-core-fixtures"), ["linux"], input);
			assert.deepEqual(targets(result, "windows-core-comparison"), ["win"], input);
			assert.equal(result.recommendations.find(s => s.suite === "windows-core-fixtures").revision, "staged");
			assert.ok(targets(result, "architecture-checks").includes("win"));
			assert.equal(result.requiredCoverage, "full");
		}
	}
	const standalone = analyze(tree, tree, [comparison]);
	assert.deepEqual(targets(standalone, "windows-core-comparison"), ["win"]);
	assert.deepEqual(targets(standalone, "architecture-checks"), []);
	assert.deepEqual(targets(standalone, "windows-core-fixtures"), []);
	const build = analyze(tree, tree, [producer]);
	assert.deepEqual(targets(build, "architecture-checks"), ["win"]);
	assert.ok(build.fallback.length);
	assert.deepEqual(targets(analyze(tree, tree, [contract]), "dev:test"), ["linux", "macos", "win"]);
	assert.deepEqual(targets(analyze(old, old, [sync]), "windows-core-fixtures"), []);
});

test("callback compiler pins and host validation select both SDK architecture and dev:test", () => {
	const runner = "package/scripts/test-native-sdk-architecture.mjs";
	const fixture = "package/scripts/test-native-sdk-architecture.test.mjs";
	const helper = "package/scripts/native-sdk-build-environment.mjs";
	const host = src + "shared/vendored-toolchain-host.ts";
	const inputs = [host, src + "shared/rust-version.ts", src + "shared/go-version.ts"];
	const tree = trackedFiles(runner, fixture, helper, ...inputs);
	for (const input of [...inputs, helper, runner]) {
		const r = analyze(tree, tree, [input]);
		for (const suite of ["sdk-architecture", "architecture-checks", "dev:test", "test:vm"]) {
			assert.deepEqual(targets(r, suite), ["linux", "macos", "win"], input + " " + suite);
		}
		assert.ok(r.testFiles.includes(runner) && r.testFiles.includes(fixture));
		if (input === host) {
			assert.deepEqual(r.recommendations.find(s => s.suite === "dev:test").chain, [input, helper, fixture]);
			assert.deepEqual(r.recommendations.find(s => s.suite === "sdk-architecture").chain, [input, helper, runner]);
		}
	}
	const unit = analyze(tree, tree, [fixture]);
	assert.deepEqual(targets(unit, "sdk-architecture"), []);
	assert.ok(unit.fallback.length);
});

test("a release contract reading an unknown source retains fixture-only fallback", () => {
	const input = src + "unknown.zzz.ts";
	const contract = "package/scripts/windows-release-validation.test.mjs";
	const tree = { revision: "fixture", files: new Map([[input, ""], [contract, 'readFileSync("unknown.zzz.ts");']]) };
	const r = analyze(tree, tree, [input]);
	assert.deepEqual(targets(r, "test:windows-release-contract"), ["win"]);
	assert.ok(r.fallback.includes("Fixture-only coverage: " + input));
});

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
			"sdks/main/proc/native.ts": 'function configure() { return require("../../../preload/.generated/compiled"); }',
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

	// A non-source file can be the only change. Its name is an input even
	// when its contents cannot be parsed, and even after it is deleted.
	const icon = join(root, "templates/spark-example/icon.png");
	mkdirSync(dirname(icon), { recursive: true });
	writeFileSync(icon, Buffer.from([0, 255, 1]));
	for (const change of ["add", "delete"]) {
		if (change === "delete") rmSync(icon);
		git("add", "--", "templates");
		git("commit", "-qm", change + " icon");
		const asset = plan(root, "HEAD^");
		assert.deepEqual(targets(asset, "test:templates"), ["linux", "macos", "win"]);
		assert.deepEqual(targets(asset, "template-acceptance"), ["linux", "macos", "win"]);
		assert.ok(asset.fallback.length);
	}

	const rust = "kitchen/scripts/test-rust-webview-observations.mjs";
	mkdirSync(dirname(join(root, rust)), { recursive: true });
	writeFileSync(join(root, rust), "throw Error('never run this fixture');");
	const lock = "kitchen/Cargo.lock";
	writeFileSync(join(root, lock), "version = 4");
	git("add", "kitchen");
	git("commit", "-qm", "Kitchen observation task");
	rmSync(join(root, lock));
	git("add", "--", lock);
	git("commit", "-qm", "remove lock");
	const removed = plan(root, "HEAD^");
	assert.deepEqual(removed.changed, [lock]);
	assert.deepEqual(targets(removed, "test:rust-webview-observations"), ["linux", "macos", "win"]);
	assert.deepEqual(removed.recommendations[0].chain, [lock, rust]);
	assert.equal(removed.recommendations[0].revision, removed.base);
	assert.ok(removed.fallback.includes("Unknown, build or policy input: " + lock));

	const namedInputs = [
		[src + "native/linux/tests/cef_runtime.Dockerfile", src + "native/linux/tests/verify_cef_isolated.sh", "cef-isolated"],
		[".github/workflows/windows-core-sync.yml", "package/scripts/build-windows-core-fixtures.mjs", "windows-core-fixtures"],
		["package/scripts/perf/rpc/bridge.zig.part", "package/scripts/perf/rpc/bench.mjs", "spark-rpc"],
		["package/scripts/perf/app/editor/view.html", "package/scripts/perf/app/studio.py", "spark-studio"],
		[".github/actions/spark-scene/action.yml", "package/scripts/perf/scene/bench.mjs", "spark-scene"],
		[src + "browser/hop/package-lock.json", src + "browser/hop/test-surface.mjs", "spark-bindings"],
		[src + "ui-core/src/components/electrobun.css", src + "browser/gpu-ui/components/layout.test.mjs", "spark-sdk",
			'readFileSync(new URL("../../../ui-core/src/components/electrobun.css", import.meta.url));'],
	];
	for (const [asset, runner, , body] of namedInputs) {
		for (const name of [asset, runner]) {
			mkdirSync(dirname(join(root, name)), { recursive: true });
			writeFileSync(join(root, name), name === asset ? Buffer.from([0, 255]) : body ?? "throw Error('must never run');");
		}
	}
	git("add", "--", ...namedInputs.flatMap(([asset, runner]) => [asset, runner]));
	git("commit", "-qm", "stage runtime inputs");
	for (const [asset] of namedInputs) rmSync(join(root, asset));
	git("add", "-u", "--", ...namedInputs.map(([asset]) => asset));
	git("commit", "-qm", "remove runtime inputs");
	const inputs = plan(root, "HEAD^");
	for (const [asset, runner, suite] of namedInputs) {
		const match = inputs.recommendations.find(s => s.suite === suite);
		assert.deepEqual(match?.chain, [asset, runner]);
		assert.equal(match.revision, inputs.base);
		assert.ok(inputs.fallback.includes("Unknown, build or policy input: " + asset));
	}

	// Exercise the Git snapshot path for a workflow the planner has never seen.
	const contract = "package/scripts/release-publication-contract.test.mjs";
	const registry = [contract, "package/hutch.config.ts", "package/scripts/check-release.ts", "package/scripts/test-vm.ts"];
	for (const file of registry) writeFileSync(join(root, file), readFileSync(new URL("../../" + file, import.meta.url)));
	git("add", "--", ...registry);
	git("commit", "-qm", "register publication checks");
	const entry = ".github/workflows/new.diagnostic.yml";
	writeFileSync(join(root, entry), "on: workflow_dispatch\n");
	for (const action of ["add", "delete"]) {
		if (action === "delete") rmSync(join(root, entry));
		git("add", "--", entry);
		git("commit", "-qm", action + " new workflow");
		const change = plan(root, "HEAD^");
		assert.deepEqual(change.changed, [entry]);
		for (const suite of ["test:version-bump", "test:vm"]) {
			assert.deepEqual(targets(change, suite), ["linux", "macos", "win"]);
			const hit = change.recommendations.find(r => r.suite === suite);
			assert.deepEqual(hit.chain, [entry, contract]);
			assert.equal(hit.revision, action === "add" ? change.head : change.base);
		}
		assert.deepEqual(targets(change, "architecture-checks"), []);
		assert.ok(change.testFiles.includes(contract));
		assert.ok(change.fallback.includes("Unknown, build or policy input: " + entry));
		assert.ok(change.advisoryOnly);
		assert.equal(change.requiredCoverage, "full");
	}
});

test("the publication scan supplements workflow jobs only for registered top-level .yml reads", () => {
	const contract = "package/scripts/release-publication-contract.test.mjs";
	const config = "package/hutch.config.ts";
	const workflow = ".github/workflows/webview-performance.yml";
	const driver = "package/scripts/perf/webview/paired.py";
	const current = trackedFiles(contract, config, workflow, driver, "package/scripts/check-release.ts", "package/scripts/test-vm.ts");
	const result = analyze(current, current, [workflow]);
	assert.deepEqual(targets(result, "webview-performance"), ["linux"]);
	assert.deepEqual(targets(result, "test:version-bump"), ["linux", "macos", "win"]);
	assert.deepEqual(targets(result, "test:vm"), ["linux", "macos", "win"]);
	assert.ok(result.testFiles.includes(driver) && result.testFiles.includes(contract));
	assert.deepEqual(targets(analyze(current, current, [driver]), "test:version-bump"), []);
	current.inputPaths = new Set([".github/workflows/nested/probe.yml", ".github/workflows/probe.yaml",
		".github/workflows/probe.yml.bak", ".github/workflows/probe.YML", ".github/actions/probe.yml"]);
	for (const input of current.inputPaths) {
		assert.deepEqual(targets(analyze(current, current, [input]), "test:version-bump"), [], input);
	}
	const removed = { revision: "unregistered", files: new Map(current.files).set(config,
		current.files.get(config).replace("scripts/release-publication-contract.test.mjs", "scripts/other.test.mjs")) };
	const disabled = { revision: "no-scan", files: new Map(current.files).set(contract,
		current.files.get(contract).replace("readdirSync(directory)", "[]")) };
	const disconnected = analyze(removed, disabled, [workflow]);
	assert.ok(!disconnected.testFiles.includes(contract));
	assert.deepEqual(targets(disconnected, "test:version-bump"), []);
	assert.deepEqual(targets(disconnected, "test:vm"), []);
	assert.deepEqual(targets(disconnected, "webview-performance"), ["linux"]);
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

test("resource route vectors reach all five SDK preflight tests and require full coverage", () => {
	const vectors = "sdks/zig/resource-routes.txt";
	const tests = ["sdks/go/webview_resources_test.go", "sdks/odin/webview_resources_test.odin",
		"sdks/main/proc/webviewResources.test.ts"];
	// The vector path already selects the native SDK group. Check traversal
	// through each embedded test module using its downstream contract.
	const contract = "shared/native-symbol-contract.test.ts";
	for (const sdk of ["sdks/rust/electrobun.rs", "sdks/zig/electrobun.zig"]) {
		const r = check(vectors, sources(vectors, sdk, contract, ...tests));
		for (const file of tests) assert.ok(r.testFiles.includes(src + file), file);
		assert.ok(r.testFiles.includes(src + contract), sdk);
		assert.ok(r.fallback.some(reason => reason.includes(vectors)));
	}
	assert.ok(!check(vectors, sources(vectors, contract, ...tests)).testFiles.includes(src + contract));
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

test("Core host transport follows its spawned peers and the primary VM task, independently of secondary synchronization", () => {
	const scripts = "package/scripts/";
	const host = scripts + "core-host-transport.test.mjs";
	const peer = scripts + "fixtures/core-host-transport-peer.ts";
	const wake = scripts + "fixtures/core-host-wake-lifetime.ts";
	const config = "package/hutch.config.ts";
	const release = scripts + "check-release.ts";
	const vm = scripts + "test-vm.ts";
	const task = "test:core-host-transport";
	const platforms = ["linux", "macos", "win"];
	const active = trackedFiles(host, peer, wake, config, release, vm);
	const without = (file, pattern) => ({ revision: "removed", files: new Map(active.files)
		.set(file, active.files.get(file).replace(pattern, "// $&")) });
	const disabled = without(config, /^.*"test:core-host-transport":.*$/m);
	const unlisted = without(release, /^.*"test:core-host-transport"\].*$/m);
	const local = without(vm, /^.*\["scripts\/check-release\.ts", "release-vm"\].*$/m);
	for (const input of [host, peer, wake]) {
		const r = analyze(active, active, [input]);
		assert.deepEqual(targets(r, task), platforms);
		assert.deepEqual(targets(r, "test:vm"), platforms);
		// check-release.ts has an architecture list, but the secondary job
		// calls createArchitectureTestCommands and runs synchronization only.
		assert.deepEqual(targets(r, "architecture-checks"), []);
		assert.deepEqual(r.recommendations.find(s => s.suite === "test:vm").chain, input === host ? [host] : [input, host]);
		assert.ok(r.fallback.length && r.advisoryOnly);
		assert.equal(r.requiredCoverage, "full");
		assert.deepEqual(analyze(disabled, disabled, [input]).recommendations, []);
		for (const tree of [unlisted, local]) {
			const direct = analyze(tree, tree, [input]);
			assert.deepEqual(targets(direct, task), platforms);
			assert.deepEqual(targets(direct, "test:vm"), []);
		}
		for (const [base, head] of [[active, disabled], [disabled, active]]) {
			const result = analyze(base, head, [input]);
			assert.equal(result.recommendations.find(r => r.suite === task).revision, active.revision);
		}
	}
	const retired = without(host, /^.*"core-host-wake-lifetime\.ts".*$/m);
	assert.deepEqual(targets(analyze(retired, retired, [wake]), task), []);
	assert.deepEqual(targets(analyze(retired, retired, [peer]), task), platforms);
});

test("the transport helper library follows Core sources and SDK imports without matching unrelated Zig entry points", () => {
	const scripts = "package/scripts/";
	const host = scripts + "core-host-transport.test.mjs";
	const peer = scripts + "fixtures/core-host-transport-peer.ts";
	const core = src + "core/main.zig";
	const message = src + "core/host_message.zig";
	const lifecycle = src + "sdks/main/proc/webviewLifecycle.ts";
	const wake = src + "sdks/main/proc/hostMessageWake.ts";
	const tree = trackedFiles("package/hutch.config.ts", host, peer, core, message, lifecycle, wake);
	for (const chain of [[message, core, host], [lifecycle, peer, host], [wake, host]]) {
		const result = analyze(tree, tree, [chain[0]]);
		assert.deepEqual(result.recommendations.find(r => r.suite === "test:core-host-transport").chain, chain);
	}
	for (const file of [src + "launcher/main.zig", "unrelated/core-host-transport-peer.ts"]) {
		tree.files.set(file, "");
		assert.deepEqual(targets(analyze(tree, tree, [file]), "test:core-host-transport"), []);
	}
});

test("Hutch script contracts follow their registered task and the primary VM command independently", () => {
	const config = "package/hutch.config.ts";
	const runner = "package/scripts/test-vm.ts";
	const checks = "package/scripts/check-release.ts";
	const kitchen = "kitchen/hutch.config.ts";
	const hosts = ["linux", "macos", "win"];
	const cases = [
		["dev:test", "package/scripts/dev.test.ts"],
		["dev:test", "package/scripts/dev-output.test.mjs", "package/scripts/dev.ts"],
		["test:version-bump", "package/scripts/release-publication-contract.test.mjs"],
		["test:version-bump", "package/scripts/verify-release-toolchain.test.mjs", "package/scripts/verify-release-toolchain.mjs"],
		["test:template-publisher", "scripts/publish-templates.test.mjs", "scripts/publish-templates.mjs"],
		["test:tooling", "kitchen/scripts/zig-observations.test.mjs", "kitchen/scripts/test-zig-webview-observations.mjs"],
		["test:tooling:release-vm", "kitchen/scripts/zig-observations.test.mjs"],
	];
	for (const [suite, fixture, dependency] of cases) {
		const tree = trackedFiles(config, runner, checks, kitchen, fixture, ...(dependency ? [dependency] : []));
		const local = { revision: "local", files: new Map(tree.files) };
		local.files.delete(runner);
		const old = { revision: "absent", files: new Map(local.files) };
		old.files.delete(config);
		old.files.delete(kitchen);
		for (const input of new Set([fixture, dependency ?? fixture])) {
			assert.deepEqual(targets(analyze(old, old, [input]), suite), [], input);
			assert.deepEqual(targets(analyze(local, local, [input]), suite), hosts, input);
			assert.deepEqual(targets(analyze(local, local, [input]), "test:vm"), [], input);
			for (const [before, after] of [[tree, old], [old, tree]]) {
				const result = analyze(before, after, [input]);
				assert.deepEqual(targets(result, "test:vm"), hosts, input);
				const hit = result.recommendations.find(r => r.suite === suite);
				assert.equal(hit.revision, tree.revision);
				assert.deepEqual(hit.chain, input === fixture ? [fixture] : [input, fixture]);
				assert.ok(result.fallback.includes("Unknown, build or policy input: " + input));
			}
		}
	}
});

test("a WebGPU helper launch alone does not execute the separate Node contract", () => {
	const fixture = "package/scripts/test-wgpu-templates.test.mjs";
	const config = "package/hutch.config.ts";
	const before = trackedFiles(fixture, "package/scripts/test-wgpu-templates.mjs",
		"package/scripts/test-updater-bindings.mjs", "package/scripts/test-vm.ts");
	const command = '"test:updater-unit": "node --test scripts/other.test.mjs && node scripts/test-updater-bindings.mjs"';
	before.files.set(config, command);
	const after = { revision: "registered", files: new Map(before.files) };
	after.files.set(config, command.replace(" &&", " scripts/test-wgpu-templates.test.mjs &&"));
	for (const suite of ["test:updater-unit", "test:vm"]) {
		assert.deepEqual(targets(analyze(before, before, [fixture]), suite), []);
		const result = analyze(before, after, [fixture]);
		assert.deepEqual(targets(result, suite), ["linux", "macos", "win"]);
		assert.equal(result.recommendations.find(r => r.suite === suite).revision, after.revision);
	}
});

test("impact and sidecar contracts require the actual Node step in a matching workflow", () => {
	const report = ".github/workflows/performance.yml";
	const manual = ".github/workflows/packaged-sidecars.yml";
	const dir = "package/scripts/packaged-sidecars/";
	const cases = [
		...["", "-forecast", "-history", "-native", "-replay"].map(suffix => [
			[report], "package/scripts/test-impact" + suffix, ["performance-contracts"], ["linux"]]),
		[[manual, dir + "parents.mjs", dir + "helpers.mjs"], dir + "matrix",
			["packaged-parents", "packaged-helpers"], ["linux", "macos", "win"]],
	];
	for (const [commands, stem, suites, platforms] of cases) {
		const fixture = stem + ".test.mjs";
		const input = stem + ".mjs";
		const paths = stem === dir + "matrix" ? [fixture] : [fixture, input];
		const tree = trackedFiles(...commands, ...paths);
		const old = { revision: "absent", files: new Map(tree.files) };
		const workflow = commands[0];
		old.files.set(workflow, tree.files.get(workflow).replaceAll("node --test ", "# node --test "));
		for (const path of paths) for (const suite of suites) {
			assert.deepEqual(targets(analyze(old, old, [path]), suite), [], path);
			for (const [before, after] of [[tree, old], [old, tree]]) {
				const result = analyze(before, after, [path]);
				assert.deepEqual(targets(result, suite), platforms, path);
				const hit = result.recommendations.find(r => r.suite === suite);
				assert.equal(hit.revision, tree.revision);
				assert.equal(hit.chain.at(-1), fixture);
				assert.ok(result.fallback.length);
			}
		}
	}
});

test("managed Zig restore follows only its active release, VM and hosted smoke jobs", () => {
	const dir = ".github/actions/managed-compiler/";
	const action = dir + "action.yml";
	const pin = dir + "electrobun.config.ts";
	const cache = dir + "cache.mjs";
	const workflow = name => ".github/workflows/" + name + ".yml";
	const flows = ["release", "test-vm", "desktop-smoke", "source-desktop-smoke", "packaged-sidecars"].map(workflow);
	const current = trackedFiles(...flows, pin, cache, action, "scripts/desktop-smoke/run.mjs", "scripts/desktop-smoke/source-run.mjs",
		"package/hutch.config.ts", "package/scripts/test-vm.ts", src + "hop/native/test-sidecars.mjs",
		src + "hop/native/test-sidecars.test.mjs", "package/scripts/packaged-sidecars/parents.mjs");
	// The standalone workflow initially used setup-zig, even though it
	// imported the same test-sidecars module as the release build.
	const invocation = "uses: ./.github/actions/managed-compiler";
	current.files.set(flows[4], current.files.get(flows[4]).replace(invocation, "uses: mlugg/setup-zig@v2"));
	const old = { revision: "commented", files: new Map(current.files) };
	for (const flow of flows) old.files.set(flow, current.files.get(flow).replaceAll(invocation, "# " + invocation));
	const all = ["linux", "macos", "win"];
	for (const input of [pin, cache, action]) {
		assert.deepEqual(analyze(old, old, [input]).recommendations, [], input);
		for (const [a, b] of [[old, current], [current, old]]) {
			const r = analyze(a, b, [input]);
			for (const suite of ["test:vm", "architecture-checks", "spark-sidecars", "desktop-smoke"]) {
				assert.deepEqual(targets(r, suite), suite === "desktop-smoke" ? ["macos", "win"] : all, input);
				const hit = r.recommendations.find(item => item.suite === suite);
				assert.equal(hit.revision, current.revision);
				assert.deepEqual(hit.chain, [pin, cache, action].slice([pin, cache, action].indexOf(input)));
			}
			for (const suite of ["source-desktop-smoke", "spark-kitchen", "packaged-parents", "zig-cache"])
				assert.deepEqual(targets(r, suite), [], input);
			assert.ok(r.fallback.includes("Unknown, build or policy input: " + input));
		}
	}
	const withoutPlan = { ...current, files: new Map(current.files).set(action, "# node \"$GITHUB_ACTION_PATH/cache.mjs\" plan") };
	assert.deepEqual(targets(analyze(old, withoutPlan, [pin]), "test:vm"), []);
	const ungated = { ...current, files: new Map(current.files)
		.set(flows[2], current.files.get(flows[2]).replaceAll("if: runner.environment == 'github-hosted'", "")) };
	assert.deepEqual(targets(analyze(ungated, ungated, [cache]), "desktop-smoke"), all);
});

test("the desktop Python cache follows Windows callers and the independent cross-platform Node contracts", () => {
	const dir = ".github/actions/windows-arm-desktop-python/";
	const action = dir + "action.yml";
	const helper = dir + "cache.mjs";
	const contract = dir + "cache.test.mjs";
	const suites = ["desktop-smoke", "source-desktop-smoke", "zig-cache"];
	const workflows = suites.map(name => ".github/workflows/" + name + ".yml");
	const driver = "scripts/desktop-smoke/source-run.mjs";
	const other = ".github/actions/managed-compiler/cache.mjs";
	const active = trackedFiles(action, helper, contract, ...workflows, driver, other);
	const all = ["linux", "macos", "win"];
	const cacheOnly = { revision: "cache", files: new Map(active.files) };
	const retired = { revision: "removed", files: new Map(active.files) };
	for (const flow of workflows) {
		const body = active.files.get(flow).replace(contract, "unrelated/cache.test.mjs");
		cacheOnly.files.set(flow, body);
		retired.files.set(flow, body.replace("uses: ./" + dir.slice(0, -1), "# removed"));
	}
	for (const input of [helper, action, contract]) {
		assert.deepEqual(analyze(retired, retired, [input]).recommendations, []);
		const direct = analyze(cacheOnly, cacheOnly, [input]);
		for (const suite of suites) assert.deepEqual(targets(direct, suite), input === contract ? [] : ["win"]);
		for (const [before, after] of [[active, retired], [retired, active]]) {
			const r = analyze(before, after, [input]);
			for (const suite of ["desktop-smoke", "zig-cache"]) assert.deepEqual(targets(r, suite), all);
			assert.deepEqual(targets(r, "source-desktop-smoke"), input === contract ? [] : ["win"]);
			assert.deepEqual(targets(r, "test:vm"), []);
			assert.ok(r.testFiles.includes(contract) && r.fallback.length && r.advisoryOnly);
			assert.equal(r.requiredCoverage, "full");
		}
	}
	assert.deepEqual(targets(analyze(active, active, [workflows[1]]), "zig-cache"), all);
	const noPlan = { revision: "removed", files: new Map(cacheOnly.files).set(action, '# node "$env:GITHUB_ACTION_PATH/cache.mjs" plan') };
	assert.deepEqual(analyze(noPlan, noPlan, [helper]).recommendations, []);
	for (const input of [driver, other]) assert.ok(!analyze(active, active, [input]).testFiles.includes(contract));
});

test("managed Zig separates warming contracts, generated lock checks and packaged cold starts", () => {
	const dir = ".github/actions/managed-compiler/";
	const action = dir + "action.yml";
	const cache = dir + "cache.mjs";
	const contract = dir + "cache.test.mjs";
	const lock = dir + ".hutch/dependencies.lock";
	const warm = ".github/workflows/zig-cache.yml";
	const packaged = ".github/workflows/packaged-sidecars.yml";
	const parent = "package/scripts/packaged-sidecars/parents.mjs";
	const helper = "package/scripts/packaged-sidecars/helpers.mjs";
	const hutch = dir + "hutch.config.ts";
	const build = dir + "build.zig";
	const uses = "uses: ./.github/actions/managed-compiler";
	const all = ["linux", "macos", "win"];
	const current = trackedFiles(warm, action, cache, contract, hutch, build, parent, helper, packaged);
	current.inputPaths = new Set([lock, "unrelated/hutch.lock"]);
	// Also exercise the new call shape when testing the planner on older
	// revisions that only ship the warm-job form of the action.
	if (!current.files.get(action).includes("inputs.add-to-path")) {
		current.files.set(packaged, "- " + uses + "\n  with:\n    add-to-path: 'true'\n" + current.files.get(packaged));
		current.files.set(action, current.files.get(action).replace("inputs.seed == 'true'",
			"(inputs.seed == 'true' || inputs.add-to-path == 'true')"));
	}
	const restore = { ...current, revision: "restore", files: new Map(current.files)
		.set(packaged, current.files.get(packaged).replace("add-to-path: 'true'", "add-to-path: 'false'")) };
	const inactive = { ...current, revision: "removed", files: new Map(current.files) };
	inactive.files.delete(packaged);
	inactive.files.delete(warm);
	for (const input of [action, cache, hutch, build, lock, contract]) {
		assert.deepEqual(targets(analyze(inactive, inactive, [input]), "zig-cache"), []);
		for (const [a, b] of [[inactive, current], [current, inactive]]) {
			const r = analyze(a, b, [input]);
			assert.deepEqual(targets(r, "zig-cache"), all, input);
			assert.deepEqual(targets(r, "test:vm"), []);
			for (const suite of ["packaged-parents", "packaged-helpers"]) {
				assert.deepEqual(targets(r, suite), input === contract ? [] : all, input);
				if (input === hutch || input === build)
					assert.deepEqual(r.recommendations.find(hit => hit.suite === suite).chain, [input, lock, suite === "packaged-parents" ? parent : helper]);
				assert.deepEqual(targets(analyze(restore, restore, [input]), suite), [action, cache].includes(input) ? all : [], input);
			}
			assert.equal(r.requiredCoverage, "full");
		}
	}
	const noTests = { ...current, files: new Map(current.files).set(warm, current.files.get(warm).replace("node --test", "# node --test")) };
	assert.deepEqual(targets(analyze(noTests, noTests, [contract]), "zig-cache"), []);
	assert.deepEqual(analyze(current, current, ["unrelated/hutch.lock"]).recommendations, []);
});

test("the managed Hutch pin reaches the real release pin contract without aliasing other manifests", () => {
	const pin = ".github/actions/managed-compiler/hutch.config.ts";
	const contract = "package/scripts/verify-release-toolchain.test.mjs";
	const tree = trackedFiles(pin, contract, "package/hutch.config.ts", "package/scripts/dev.test.ts");
	const r = analyze(tree, tree, [pin]);
	assert.deepEqual(r.recommendations.find(s => s.suite === "test:version-bump").chain, [pin, contract]);
	assert.equal(r.testFiles.includes("package/scripts/dev.test.ts"), false);
});

test("Namespace contracts follow cache preparation separately from VM and architecture checks", () => {
	const action = ".github/actions/namespace-build-cache/action.yml";
	const shared = "package/scripts/namespace-build-cache.test.mjs";
	const desktop = "package/scripts/namespace-build-cache-desktop.test.mjs";
	const helper = "package/scripts/namespace-build-cache.mjs";
	const windows = ".github/actions/namespace-build-cache/windows-cache-identity.test.mjs";
	const suite = "namespace-cache-contracts";
	for (const workflow of [".github/workflows/test-vm.yml", ".github/workflows/release.yml"]) {
		const current = trackedFiles(workflow, action, shared, desktop, helper, windows);
		const inactive = { revision: "unused", files: new Map(current.files)
			.set(workflow, "# uses: ./.github/actions/namespace-build-cache") };
		const disabled = { revision: "disabled", files: new Map(current.files)
			.set(action, current.files.get(action).replaceAll("node --test ", "# node --test ")) };
		for (const input of [shared, desktop, helper, windows]) {
			assert.deepEqual(targets(analyze(inactive, disabled, [input]), suite), [], input);
			for (const [base, head] of [[current, inactive], [disabled, current]]) {
				const result = analyze(base, head, [input]);
				assert.deepEqual(targets(result, suite), input === windows ? ["win"] : ["linux", "macos", "win"], input);
				assert.deepEqual(targets(result, "test:vm"), [], input);
				assert.deepEqual(targets(result, "architecture-checks"), [], input);
				const hit = result.recommendations.find(item => item.suite === suite);
				assert.equal(hit.revision, current.revision);
				if (input === helper) {
					assert.equal(hit.chain[0], helper);
					assert.ok(result.testFiles.includes(shared) && result.testFiles.includes(desktop));
				} else {
					assert.deepEqual(hit.chain, [input]);
					assert.ok(result.testFiles.includes(input));
				}
				assert.ok(result.fallback.includes("Unknown, build or policy input: " + input));
				assert.equal(result.requiredCoverage, "full");
			}
		}
		const guard = workflow.endsWith("release.yml") ? "matrix.platform == 'linux'" : "runner.os == 'Linux'";
		const legacy = { revision: "linux", files: new Map(current.files)
			.set(workflow, "- name: Cache\n  if: " + guard + "\n  uses: ./.github/actions/namespace-build-cache")
			.set(action, "run: node --test " + shared) };
		assert.deepEqual(targets(analyze(legacy, legacy, [helper]), suite), ["linux"]);
		assert.deepEqual(targets(analyze(legacy, legacy, [desktop]), suite), []);
	}
});

test("only real nested imports can promote an indirect script to a contract", () => {
	const input = "package/scripts/source.mjs";
	const script = "package/scripts/test-impact.mjs";
	const fixture = "package/scripts/test-impact.test.mjs";
	const tree = { revision: "contracts", files: new Map([
		[".github/workflows/performance.yml", "run: node --test package/scripts/test-impact*.test.mjs"],
		[input, ""], [script, 'import "./source.mjs";'], [fixture, 'const example = "test-impact.mjs";'],
	]) };
	assert.deepEqual(targets(analyze(tree, tree, [input]), "performance-contracts"), []);
	tree.files.set(fixture, 'import "./test-impact.mjs";');
	const result = analyze(tree, tree, [input]);
	assert.deepEqual(result.recommendations.find(item => item.suite === "performance-contracts").chain, [input, script, fixture]);
	assert.ok(result.fallback.includes("Fixture-only coverage: " + input));
});

test("packaged Bun AOT follows the launcher, devkit and worker SDK only on registered revisions", () => {
	const runner = "package/scripts/test-bun-aot.mjs";
	const workflow = ".github/workflows/release.yml";
	const shell = "scripts/ci-desktop-shell.mjs";
	const setup = "scripts/prepare-windows-desktop.ps1";
	const mac = src + "native/macos/nativeWrapper.mm";
	const imports = [
		["launcher/appWorker.ts", "launcher/main.ts"],
		["launcher/main_process.zig", "launcher/main.zig"],
		["sdks/main/core/Utils.ts", "sdks/main/index.ts"],
		["shared/bun-version.ts", "shared/native-devkit-manifest.ts"],
	].map(pair => pair.map(file => src + file));
	const direct = [runner, "package/hutch.config.ts", "package/scripts/test-native-sdk-architecture.mjs",
		"package/scripts/packaged-sidecars/common.mjs", "package/scripts/verify-architecture-devkit.mjs",
		src + "launcher/build.zig", shell];
	const active = trackedFiles(...direct, ...imports.flat(), setup);
	active.files.set(mac, "");
	const step = ["- name: Prepare Windows", "  run: |", "    & ./" + setup,
		"- name: Test packaged Bun AOT launcher and worker", "  if: hashFiles('" + runner + "') != ''",
		"  shell: node " + shell + " {0} 450",
		"  run: ${{ runner.os == 'Linux' && 'dbus-run-session -- xvfb-run -a ' || '' }}node " + runner + " package/dist"].join("\n");
	active.files.set(workflow, step);
	const old = { revision: "local-only", files: new Map(active.files).set(workflow, step.replace("run: $", "# run: $")) };
	for (const [input, via] of [...imports, ...[...direct, workflow, setup, mac].map(file => [file])]) {
		assert.deepEqual(targets(analyze(old, old, [input]), "bun-aot"), [], input);
		for (const [before, after] of [[old, active], [active, old]]) {
			const result = analyze(before, after, [input]);
			const expected = input === setup ? ["win"] : input === mac ? ["macos"] : ["linux", "macos", "win"];
			assert.deepEqual(targets(result, "bun-aot"), expected, input);
			const probe = result.recommendations.find(r => r.suite === "bun-aot");
			assert.equal(probe.revision, active.revision);
			if (via) assert.deepEqual(probe.chain, [input, via, runner]);
			assert.ok(result.testFiles.includes(runner));
			assert.equal(result.requiredCoverage, "full");
			assert.equal(result.advisoryOnly, true);
		}
	}
	for (const input of ["kitchen/hutch.config.ts", "templates/other/worker.ts", src + "hop/native/aot/compile.mjs"]) {
		active.files.set(input, "");
		assert.deepEqual(targets(analyze(active, active, [input]), "bun-aot"), [], input);
	}
	const missing = { revision: "without-probe", files: new Map(active.files) };
	missing.files.delete(runner);
	assert.deepEqual(targets(analyze(old, missing, [imports[0][0]]), "bun-aot"), []);
});

test("manual packaged hosts and helpers follow separate input sets on either revision", () => {
	const workflow = ".github/workflows/packaged-sidecars.yml";
	const dir = "package/scripts/packaged-sidecars/";
	const parents = dir + "parents.mjs";
	const helpers = dir + "helpers.mjs";
	const onlyParents = [dir + "main.go", dir + "guest.ts", src + "sdks/go/library_windows.go",
		src + "sdks/odin/sidecar_smoke/main.odin", "templates/rust-flock-wgpu/Cargo.lock"];
	const onlyHelpers = [dir + "host.ts", src + "hop/native/fixture/sidecar/echo.ts"];
	const shared = [workflow, src + "core/sidecar_abi.zig", src + "core/sidecar_windows.zig", src + "core/sidecar_fixture.zig"];
	const now = trackedFiles(parents, helpers, ...shared, ...onlyParents, ...onlyHelpers, dir + "common.mjs",
		src + "core/sidecar_manifest.zig", src + "core/sidecar.zig");
	now.files.set("unrelated/main.go", "");
	const old = { ...now, revision: "not-dispatched", files: new Map(now.files).set(workflow, "# run: node " + parents) };
	for (const input of [...onlyParents, ...onlyHelpers, ...shared, "unrelated/main.go"]) {
		for (const [suite, paths, runner] of [
			["packaged-parents", onlyParents, parents], ["packaged-helpers", onlyHelpers, helpers],
		]) {
			assert.deepEqual(targets(analyze(old, old, [input]), suite), [], input);
			const required = paths.includes(input) || shared.includes(input);
			for (const [before, after] of [[old, now], [now, old]]) {
				const result = analyze(before, after, [input]);
				assert.deepEqual(targets(result, suite), required ? ["linux", "macos", "win"] : [], suite + " " + input);
				if (required) assert.ok(result.testFiles.includes(runner));
			}
		}
	}
});

test("packaged sidecars follow the portable workers, compiler, Zig SDK and RPC app only in their revision", () => {
	const runner = src + "hop/native/test-sidecars.mjs";
	const verifier = src + "hop/native/test-sidecars.test.mjs";
	const witness = src + "hop/native/fixture/sidecar/witness.c";
	const worker = src + "hop/native/fixture/sidecar/linger.ts";
	const imageHost = src + "hop/native/images.zig";
	const imageCore = src + "core/native_image.zig";
	const reader = src + "sdks/main/__tests__/sidecar-rpc-echo.zig";
	const rpc = src + "sdks/main/__tests__/sidecar-rpc.app.ts";
	const sdk = src + "sdks/zig/sidecar_rpc.zig";
	const icon = src + "sdks/hop/starter/icon.ico";
	const helper = "package/scripts/test-native-sdk-architecture.mjs";
	const policy = "package/scripts/native-sdk-architecture-policy.mjs";
	const old = { revision: "mac", files: new Map([[runner, ""], [witness, ""], [reader, ""], [rpc, ""]]) };
	const portable = { revision: "portable", inputPaths: new Set([icon]), files: new Map([...old.files,
		[runner, 'import "../../../scripts/test-native-sdk-architecture.mjs"; const app = "index.ts", worker = "index.js";'],
		[helper, 'import "./native-sdk-architecture-policy.mjs";'], [policy, ""],
		[verifier, 'import "./test-sidecars.mjs"; const file = "index.js";'], [worker, ""], [sdk, ""],
		[imageHost, ""], [imageCore, ""],
		[reader, 'const rpc = @import("rpc");'], ["scratch/index.ts", ""], ["scratch/index.js", ""],
	]) };
	assert.deepEqual(targets(analyze(old, old, [witness]), "spark-sidecars"), ["macos"]);
	for (const [before, after] of [[old, portable], [portable, old]]) {
		for (const input of [witness, worker, reader, rpc, sdk, icon, helper, policy, imageHost, imageCore]) {
			const result = analyze(before, after, [input]);
			assert.deepEqual(targets(result, "spark-sidecars"), ["linux", "macos", "win"], input);
			assert.ok(result.testFiles.includes(verifier));
			const linux = result.recommendations.find(r => r.suite === "spark-sidecars" && r.platform === "linux");
			assert.equal(linux.revision, "portable");
			assert.equal(linux.chain.at(-1), runner);
		}
	}
	for (const input of ["scratch/index.ts", "scratch/index.js"]) {
		assert.deepEqual(targets(analyze(old, portable, [input]), "spark-sidecars"), []);
	}
});

test("POSIX ownership probes consume a matching launcher and linked supervisor plus both native fixtures", () => {
	const probe = src + "core/test-sidecar-owner.py";
	const flow = ".github/workflows/launcher-stdio.yml";
	const tree = { revision: "paired", inputPaths: new Set([flow]), files: new Map([
		[probe, ""], [src + "core/sidecar_abi.zig", 'const owner = @import("sidecar_owner.zig");'],
		[src + "launcher/main.zig", 'const owner = @import("sidecar_owner.zig");'],
		...["core/sidecar_owner.zig", "core/sidecar_owner.c", "core/sidecar_spawn.c", "core/sidecar_owner_fixture.c",
			"core/sidecar_owner_transport_test.c", "launcher/sidecar_owner.zig"].map(name => [src + name, ""]),
	]) };
	for (const input of [flow, ...tree.files.keys()]) {
		const result = analyze(tree, tree, [input]);
		assert.deepEqual(targets(result, "posix-sidecar-owner"), ["linux", "macos"], input);
		assert.ok(result.testFiles.includes(probe));
	}
	const owner = src + "core/sidecar_owner.c";
	assert.deepEqual(targets(analyze(tree, tree, [owner]), "core-sidecars"), ["linux", "macos", "win"]);
	tree.files.delete(probe);
	assert.deepEqual(targets(analyze(tree, tree, [owner]), "posix-sidecar-owner"), []);
});

test("the original macOS sidecar probe depends on the supervisor and the teardown witness", () => {
	const files = sources("core/sidecar_spawn.c", "core/sidecar_abi.zig", "hop/native/sidecars.zig",
		"hop/native/fixture/sidecar/witness.c", "hop/native/test-sidecars.mjs");
	for (const file of ["core/sidecar_spawn.c", "hop/native/fixture/sidecar/witness.c"]) {
		const r = check(file, files);
		assert.deepEqual(targets(r, "spark-sidecars"), ["macos"]);
		assert.ok(r.testFiles.includes(src + "hop/native/test-sidecars.mjs"));
	}
});

test("the original headless Spark worker runs on every host while the macOS probe owns the witness", () => {
	const files = sources("hop/native/worker.zig", "hop/native/fixture/sidecar/echo.ts", "hop/native/fixture/sidecar/witness.c",
		"browser/hop/compiler-cli.mjs", "hop/native/test-sidecars.mjs", "hop/native/test-worker.mjs");
	for (const file of ["hop/native/worker.zig", "hop/native/fixture/sidecar/echo.ts", "browser/hop/compiler-cli.mjs"]) {
		const r = check(file, files);
		assert.deepEqual(targets(r, "spark-worker"), ["linux", "macos", "win"]);
		assert.ok(r.testFiles.includes(src + "hop/native/test-worker.mjs"));
	}
	const witness = check("hop/native/fixture/sidecar/witness.c", files);
	assert.deepEqual(targets(witness, "spark-sidecars"), ["macos"]);
	assert.deepEqual(targets(witness, "spark-worker"), []);
});

test("a compiler change selects sidecar probes only from a revision that can run them", () => {
	const compiler = src + "browser/hop/compiler-cli.mjs";
	const base = { revision: "old", files: new Map([[compiler, ""]]) };
	const head = { revision: "new", files: new Map([...base.files, [src + "hop/native/test-worker.mjs", ""],
		[src + "hop/native/test-sidecars.mjs", ""], [src + "hop/native/aot/bridge.c", ""]]) };
	for (const [a, b] of [[base, head], [head, base]]) {
		const r = analyze(a, b, [compiler]);
		for (const suite of ["spark-worker", "spark-sidecars"]) {
			assert.equal(r.recommendations.find(s => s.suite === suite)?.revision, "new");
		}
	}
	const native = analyze(base, head, [src + "hop/native/aot/bridge.c"]);
	assert.deepEqual(targets(native, "spark-sidecars"), ["macos"]);
	assert.deepEqual(targets(native, "spark-worker"), []);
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
	const before = { revision: "older", files: new Map([[src + "core/main.zig", ""]]) };
	assert.deepEqual(targets(analyze(before, before, [src + "core/main.zig"]), "launcher-arguments"), []);
	const added = analyze(before, tree, [src + "core/main.zig"]);
	assert.equal(added.recommendations.find(r => r.suite === "launcher-arguments").revision, tree.revision);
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

test("desktop Core modules reach their named JS, Go and Odin consumers across optional exports", () => {
	for (const [name, js, go = name, odin = name] of [
		["webview_policy", "webviewPolicy"], ["webview_downloads", "webviewDownloads", undefined, "webview_download"],
		["webview_output", "webviewOutput"], ["webview_resources", "webviewResources"],
		["session_network", "sessionNetwork"], ["system_appearance", "systemAppearance"],
		["power", "power"], ["clipboard", "clipboard"], ["secrets", "secrets", "secret", "secret"],
		["tray", "trayControls"], ["native_image", "NativeImage", undefined, "image"],
	]) {
		const core = "core/" + name + ".zig";
		const module = "sdks/main/" + (js === "NativeImage" ? "core/" : "proc/") + js;
		const tests = [module + ".test.ts", "sdks/go/" + go + "_test.go", "sdks/odin/" + odin + "_test.odin"];
		const files = sources(module + ".ts", "sdks/go/" + go + ".go", ...tests);
		if (name === "native_image") Object.assign(files, sources("sdks/main/__tests__/nativeImage.fixture.ts"));
		// Resource streams can be introduced after the standalone SDK bindings.
		const r = check(core, { ...files, [core]: "" });
		assert.ok(r.fallback.length, core);
		for (const file of tests) assert.ok(r.testFiles.includes(src + file), file);
		for (const suite of ["sdk-architecture", "test:updater-unit", "test:unit", "test:native-symbol-contract"]) {
			assert.deepEqual(targets(r, suite), ["linux", "macos", "win"], name);
		}
	}
});

test("virtual AssemblyScript inputs reach the component guest and its Linux binding job", () => {
	const guest = src + "browser/hop/test-component-sdk.mjs";
	const runner = src + "browser/hop/test-bindings.mjs";
	const ui = src + "sdks/hop/ui.ts";
	const tests = ["async", "json", "reactive", "reconcile"].map(name => src + "sdks/hop/" + name + ".test.ts");
	const files = new Map([[ui, ""], [runner, "await import('./test-component-sdk.mjs')"], [guest, ""],
		...tests.map(file => [file, file.endsWith("reconcile.test.ts") ? 'import { h } from "./ui"' : ""])]);
	const tree = { revision: "guest", files };
	for (const input of [ui, guest, ...tests]) {
		const r = analyze(tree, tree, [input]);
		assert.deepEqual(targets(r, "spark-bindings"), ["linux"], input);
		assert.ok(r.testFiles.includes(guest));
	}
	files.delete(guest);
	assert.deepEqual(targets(analyze(tree, tree, [ui]), "spark-bindings"), []);
});

test("the shared system observer reaches both power and appearance probes through real Spark commands", () => {
	const observer = "core/system_observer.zig";
	const files = sources(observer, "core/system_appearance.zig", "core/power.zig", "hop/native/appearance.zig",
		"hop/native/power.zig", "hop/native/test-linux.sh", "browser/hop/test-bindings.mjs",
		"browser/hop/test-appearance.mjs", "browser/hop/test-power.mjs");
	const r = check(observer, files);
	for (const file of ["test-appearance.mjs", "test-power.mjs", "test-bindings.mjs"]) {
		assert.ok(r.testFiles.includes(src + "browser/hop/" + file));
	}
	assert.deepEqual(targets(r, "spark-host"), ["linux"]);
	assert.deepEqual(targets(r, "spark-bindings"), ["linux"]);
	assert.ok(r.fallback.length);
});

test("an optional Spark image probe is only attributed to the revision containing the host", () => {
	const image = src + "core/native_image.zig";
	const probe = src + "browser/hop/test-images.mjs";
	const base = { revision: "old", files: new Map([[image, ""]]) };
	const head = { revision: "new", files: new Map([...base.files, [src + "hop/native/images.zig", ""],
		[probe, ""], [src + "browser/hop/test-bindings.mjs", "await import('./test-images.mjs')"]]) };
	assert.deepEqual(targets(analyze(base, base, [image]), "spark-bindings"), []);
	const r = analyze(base, head, [image]);
	assert.ok(r.testFiles.includes(probe));
	assert.equal(r.recommendations.find(s => s.suite === "spark-bindings").revision, "new");
});

test("symbol staging follows each release binary, verifier and host without crossing platform branches", () => {
	const scripts = "package/scripts/";
	const workflow = ".github/workflows/release.yml";
	const release = scripts + "package-release.js";
	const runner = scripts + "test-macos-native.mjs";
	const abi = src + "shared/linux-abi-release-contract.test.ts";
	const linux = scripts + "linux-release-symbols.mjs";
	const mac = scripts + "macos-release-symbols.mjs";
	const linuxTest = scripts + "linux-release-symbols.test.mjs";
	const macTest = scripts + "macos-release-symbols.test.mjs";
	const wrapper = src + "native/linux/nativeWrapper.cpp";
	const header = src + "native/linux/helper.h";
	const shortcuts = src + "native/linux/global_shortcuts.cpp";
	const shared = src + "native/shared/webview_html.cpp";
	const windows = src + "native/win/nativeWrapper.cpp";
	const extractor = src + "extractor/headless_installer.zig";
	const core = src + "core/main.zig";
	const build = "package/build.ts";
	const staged = 'await import("./macos-release-symbols.mjs");';
	const old = { revision: "mac", inputPaths: new Set([workflow]), files: new Map([
		[release, staged], [build, ""], [abi, 'read("package-release.js")'],
		[mac, ""], [macTest, 'import "./macos-release-symbols.mjs"'], [runner, '["macos-release-symbols.test.mjs"]'],
		[core, ""], [wrapper, '#include "helper.h"'], [header, ""], [extractor, ""], [shortcuts, ""], [shared, ""], [windows, ""],
		[src + "hop/native/main.zig", ""], [src + "native/macos/nativeWrapper.mm", ""],
		[scripts + "verify-macho-deployment-target.test.ts", 'import "./verify-macho-deployment-target.js"'],
		[scripts + "verify-macho-code-signing.test.ts", 'import "./verify-macho-code-signing.js"'],
		[scripts + "verify-macho-deployment-target.js", ""], [scripts + "verify-macho-code-signing.js", ""],
		[scripts + "verify-linux-elf-abi.test.ts", 'import "./verify-linux-elf-abi.js"'],
		[scripts + "verify-linux-elf-abi.js", ""],
	]) };
	const current = { ...old, revision: "both", files: new Map([...old.files,
		[release, staged + '\nawait import("./linux-release-symbols.mjs");'],
		[linux, ""], [linuxTest, 'import "./linux-release-symbols.mjs"'],
	]) };
	// Both helper and unit test may land before the packaging entry point
	// actually imports them. A filename mention isn't enough to stage a kit.
	const dormant = { ...current, revision: "dormant", files: new Map([...current.files,
		[release, staged + '\n// linux-release-symbols.mjs will be enabled later'],
	]) };
	assert.deepEqual(targets(analyze(dormant, dormant, [workflow, header]), "linux-release-symbols"), []);
	assert.deepEqual(targets(analyze(dormant, dormant, [linux]), "linux-release-symbols"), ["linux"]);
	const trace = analyze(dormant, current, [header]).recommendations.find(s => s.suite === "linux-release-symbols");
	assert.equal(trace.revision, "both");
	assert.deepEqual(trace.chain, [header, wrapper, linux, linuxTest]);
	for (const [base, head] of [[old, current], [current, old]]) {
		for (const input of [header, wrapper, shortcuts, extractor, linux, linuxTest]) {
			const r = analyze(base, head, [input]);
			assert.deepEqual(targets(r, "linux-release-symbols"), ["linux"], input);
			assert.equal(r.recommendations.find(s => s.suite === "linux-release-symbols").revision, "both");
			assert.ok(r.testFiles.includes(linuxTest) && !r.testFiles.includes(macTest), input);
			assert.deepEqual(targets(r, "test:macos-native"), []);
			assert.equal(r.requiredCoverage, "full");
			assert.equal(r.advisoryOnly, true);
		}
		for (const input of [mac, macTest, core, src + "hop/native/main.zig", src + "native/macos/nativeWrapper.mm"]) {
			const r = analyze(base, head, [input]);
			assert.deepEqual(targets(r, "test:macos-native"), ["macos"], input);
			if (input === mac || input === macTest) {
				for (const suite of ["test:vm", "architecture-checks"]) assert.deepEqual(targets(r, suite), ["macos"], suite);
				if (input === macTest) assert.deepEqual(targets(r, "test:unit"), ["macos"]);
			}
			assert.deepEqual(targets(r, "linux-release-symbols"), [], input);
			assert.ok(r.testFiles.includes(macTest) && r.testFiles.includes(runner));
		}
		for (const input of [workflow, release, build, shared]) {
			const r = analyze(base, head, [input]);
			assert.ok(r.testFiles.includes(macTest) && r.testFiles.includes(linuxTest), input);
			if (input !== shared) assert.ok(r.fallback.length);
			if (input === workflow) assert.ok(r.testFiles.includes(abi));
		}
	}
	assert.deepEqual(targets(analyze(old, old, [header]), "linux-release-symbols"), []);
	const windowsChecks = analyze(old, current, [windows]).testFiles;
	assert.ok(!windowsChecks.includes(macTest) && !windowsChecks.includes(linuxTest));
	for (const [stage, verifier, suite, other] of [
		[linux, "verify-linux-elf-abi", "test:linux-abi", "test:signing"],
		[mac, "verify-macho-deployment-target", "test:deployment-target", "test:linux-abi"],
		[mac, "verify-macho-code-signing", "test:signing", "test:linux-abi"],
	]) {
		for (const input of [stage, scripts + verifier + ".js", scripts + verifier + ".test.ts"]) {
			const result = analyze(current, current, [input]);
			assert.ok(result.testFiles.includes(scripts + verifier + ".test.ts"));
			assert.deepEqual(targets(result, suite), ["linux", "macos", "win"], input);
			assert.deepEqual(targets(result, other), []);
		}
	}
});

test("release metadata fixtures follow the packager but keep scratch build and ABI stubs local", () => {
	const scripts = "package/scripts/";
	const validator = scripts + "validate-native-devkit.test.mjs";
	const checker = scripts + "verify-linux-elf-abi.js";
	const packager = scripts + "package-release.js";
	const production = src + "shared/native-devkit-manifest.ts";
	const tree = { revision: "kit", files: new Map([
		[validator, 'copy("package-release.js"); stub("verify-linux-elf-abi.js"); stub("build.ts");'],
		[production, ""], [src + "shared/native-devkit-manifest.test.ts", 'import "./native-devkit-manifest"'],
		[packager, ""], [checker, ""], ["package/build.ts", ""],
	]) };
	for (const input of [production, packager, validator]) {
		const report = analyze(tree, tree, [input]);
		assert.deepEqual(targets(report, "test:devkit-manifest"), ["linux", "macos", "win"], input);
	}
	for (const input of [checker, "package/build.ts"]) {
		assert.ok(!analyze(tree, tree, [input]).testFiles.includes(validator), input);
	}
});

test("native harnesses follow actual shell, compiler and nested test invocations", () => {
	for (const [header, fixture, runner, suite, platform, nested] of [
		["linux/tray_image.h", "linux/tests/image_codec_test.cpp", src + "native/linux/tests/run_image_codec.sh",
			"spark-host", "linux"],
		["macos/native_image.h", "macos/native_image.test.mm", "package/scripts/test-macos-native.mjs",
			"test:macos-native", "macos", "package/scripts/test-macos-native-image.sh"],
		["win/native_image.h", "win/native_image_test.cpp", "scripts/test-spark-webview2.mjs", "spark-host", "win"],
		["win/power.h", "win/power_test.cpp", "package/scripts/test-windows-native-harness.mjs",
			"windows-native-harness", "win", src + "shared/windows-power.test.ts"],
	]) {
		const files = [src + "native/" + header, src + "native/" + fixture, runner, nested].filter(Boolean);
		const tree = { revision: "host", files: new Map(files.map(file =>
			[file, readFileSync(new URL("../../" + file, import.meta.url), "utf8")])) };
		const r = analyze(tree, tree, [files[0]]);
		assert.ok(r.fallback.length, header);
		assert.deepEqual(targets(r, suite), [platform], header);
		assert.ok(r.testFiles.includes(runner), runner);
		assert.equal(r.requiredCoverage, "full");
	}
});

test("pending session, output and resource headers retain fallback and platform ownership", () => {
	for (const header of ["webkit_session_network.h", "webkit_output.h", "webview_resources_cef.h"]) {
		const file = "native/linux/" + header;
		const r = check(file, { [file]: "", "native/linux/nativeWrapper.cpp": '#include "' + header + '"' });
		assert.ok(r.fallback.length, header);
		assert.deepEqual(targets(r, "test:vm"), ["linux"]);
		assert.deepEqual(targets(r, "sdk-architecture"), ["linux", "macos", "win"]);
	}
});

test("Windows navigation fixtures and standalone CEF resource probes remain scoped and advisory", () => {
	const native = src + "native/";
	const nav = native + "shared/windows_navigation_test.h";
	const startup = native + "win/dispatcher_startup_test.cpp";
	const tree = { revision: "host", files: new Map([nav, startup, native + "shared/windows_cef_lifecycle_test.cpp",
		native + "shared/windows_browser_behavior_test.cpp", "package/scripts/test-windows-cef-lifecycle.mjs",
		"package/scripts/test-windows-browser-behavior.mjs"].map(file =>
			[file, readFileSync(new URL("../../" + file, import.meta.url), "utf8")])) };
	const r = analyze(tree, tree, [nav]);
	assert.deepEqual(targets(r, "test:windows-cef-lifecycle"), ["win"]);
	assert.deepEqual(targets(r, "test:windows-browser-behavior"), ["win"]);
	assert.ok(r.fallback.length);
	const dispatcher = analyze(tree, tree, [startup]);
	assert.deepEqual(targets(dispatcher, "test:windows-browser-behavior"), ["win"]);
	assert.deepEqual(targets(dispatcher, "test:windows-cef-lifecycle"), []);
	const header = native + "shared/webview_resources_cef.h";
	tree.files.set(header, "");
	tree.files.set(native + "macos/webview_resources_cef.test.mm", '#include "../shared/webview_resources_cef.h"');
	tree.files.set("package/scripts/test-macos-webview-resources.sh", 'clang++ "$P/webview_resources_cef.test.mm"');
	const cef = analyze(tree, tree, [header]);
	assert.deepEqual(targets(cef, "macos-cef-resources"), ["macos"]);
	assert.deepEqual(targets(cef, "test:macos-native"), []);
	assert.ok(cef.fallback.length);
});

test("Windows DLL probes follow shared fixtures, compiler inputs and the staged wrapper", () => {
	const native = src + "native/";
	const scripts = "package/scripts/";
	const target = src + "shared/windows-build-target.ts";
	const msvc = scripts + "windows-msvc-environment.mjs";
	const arch = scripts + "windows-binary-architecture.mjs";
	const dll = native + "win/nativeWrapper.cpp";
	const header = native + "win/ui_reattach.h";
	const callbacks = native + "shared/callbacks.h";
	const session = native + "shared/webview2_session.h";
	const navigation = native + "shared/windows_navigation_test.h";
	const helper = native + "win/cef_process_helper_win.cpp";
	const fixtures = {
		sessions: "windows_session_integration_test.cpp",
		menus: "windows_menu_integration_test.cpp",
		"webview-focus": "windows_webview_focus_test.cpp",
		"cef-lifecycle": "windows_cef_lifecycle_test.cpp",
		"browser-behavior": "windows_browser_behavior_test.cpp",
	};
	const runner = name => scripts + "test-windows-" + name + ".mjs";
	const harness = trackedFiles(msvc, arch, ...Object.keys(fixtures).map(runner));
	const files = new Map([...harness.files,
		[dll, '#include "ui_reattach.h"'], [header, ""], [callbacks, ""], [helper, ""], [target, ""],
		[session, ""], [native + "shared/webview2_session_test.cpp", '#include "webview2_session.h"'],
		[navigation, ""], [native + "shared/session_network.h", ""], [native + "shared/webview_output.h", ""],
		[native + "win/window_controls.h", ""], ["unrelated/windows_session_integration_test.cpp", ""],
	]);
	for (const [name, fixture] of Object.entries(fixtures)) {
		let source = '#include "callbacks.h"';
		if (name === "sessions") source += '\n#include "session_network.h"\n#include "webview_output.h"';
		if (name === "menus") source += '\n#include "../win/window_controls.h"';
		if (["browser-behavior", "cef-lifecycle"].includes(name)) source += '\n#include "windows_navigation_test.h"';
		files.set(native + "shared/" + fixture, source);
	}
	const current = { revision: "current", files };
	const old = { revision: "old", files: new Map([[dll, ""], [header, ""], [helper, ""]]) };
	const all = Object.keys(fixtures);
	for (const [file, expected] of [
		...[target, msvc, arch, callbacks, dll, header].map(input => [input, all]),
		[session, ["sessions"]], [native + "shared/session_network.h", ["sessions"]],
		[native + "shared/webview_output.h", ["sessions"]], [native + "win/window_controls.h", ["menus"]],
		[helper, ["cef-lifecycle"]], [navigation, ["cef-lifecycle", "browser-behavior"]],
		["unrelated/windows_session_integration_test.cpp", []],
		...all.flatMap(name => [[runner(name), [name]], [native + "shared/" + fixtures[name], [name]]]),
	]) {
		const result = analyze(old, current, [file]);
		for (const name of all) {
			const selected = expected.includes(name);
			assert.deepEqual(targets(result, "test:windows-" + name), selected ? ["win"] : [], file + " " + name);
			assert.equal(result.testFiles.includes(runner(name)), selected, file);
		}
		assert.deepEqual(targets(result, "macos-cef-resources"), []);
		assert.equal(result.advisoryOnly, true);
		assert.equal(result.requiredCoverage, "full");
	}
	const removed = analyze(current, old, [header]).recommendations.find(s => s.suite === "test:windows-sessions");
	assert.equal(removed.revision, "current");
	assert.deepEqual(removed.chain, [header, dll, runner("sessions")]);
});

test("Windows desktop setup reaches only workflows and native probes that use it in that revision", () => {
	const setup = "scripts/prepare-windows-desktop.ps1";
	const shell = "scripts/ci-desktop-shell.mjs";
	const flow = name => ".github/workflows/" + name + ".yml";
	const workflows = ["release", "test-vm", "desktop-smoke", "source-desktop-smoke"].map(flow);
	const probes = ["sessions", "menus", "browser-behavior", "webview-focus", "cef-lifecycle"];
	const contract = "package/scripts/release-publication-contract.test.mjs";
	const current = trackedFiles(setup, shell, contract, ...workflows, ...probes.map(name => "package/scripts/test-windows-" + name + ".mjs"));
	const before = { revision: "old", files: new Map(current.files) };
	for (const workflow of workflows) {
		before.files.set(workflow, "# & ./" + setup + "\nif: hashFiles('" + setup + "')");
	}
	assert.deepEqual(analyze(before, before, [setup]).recommendations, []);
	for (const [a, b] of [[before, current], [current, before]]) {
		const result = analyze(a, b, [setup]);
		assert.equal(result.requiredCoverage, "full");
		assert.ok(result.testFiles.includes(contract));
		assert.ok(result.fallback.includes("Unknown, build or policy input: " + setup));
		for (const [index, suite] of ["architecture-checks", "test:vm", "desktop-smoke", "source-desktop-smoke"].entries()) {
			const match = result.recommendations.find(item => item.suite === suite);
			assert.deepEqual(match.chain, [setup, workflows[index]]);
			assert.equal(match.revision, current.revision);
			assert.deepEqual(targets(result, suite), ["win"]);
		}
		for (const name of probes) assert.deepEqual(targets(result, "test:windows-" + name), ["win"]);
		assert.ok(result.recommendations.every(item => item.platform === "win"));
	}
	const viaShell = analyze(before, current, [shell]);
	assert.deepEqual(targets(viaShell, "desktop-smoke"), ["win"]);
	assert.deepEqual(targets(viaShell, "source-desktop-smoke"), []);
	assert.deepEqual(targets(analyze(before, current, [flow("test-vm")]), "test:vm"), ["win"]);
});

test("desktop workflow and Python driver edits reach both full smoke matrices before and after Windows setup", () => {
	const dir = "scripts/desktop-smoke/";
	const driver = dir + "desktop.py";
	const testFile = dir + "test_desktop.py";
	const published = ".github/workflows/desktop-smoke.yml";
	const source = ".github/workflows/source-desktop-smoke.yml";
	const vm = ".github/workflows/test-vm.yml";
	const tree = trackedFiles(published, source, vm, "package/hutch.config.ts", "package/scripts/test-vm.ts",
		driver, testFile, dir + "run.mjs", dir + "source-run.mjs", "package/scripts/perf/run.test.mjs");
	const all = ["linux", "macos", "win"];
	for (const input of [driver, testFile, published, source, vm]) {
		const report = analyze(tree, tree, [input]);
		assert.deepEqual(targets(report, "desktop-smoke"), input === source || input === vm ? [] : all, input);
		assert.deepEqual(targets(report, "source-desktop-smoke"), input === published || input === vm ? [] : all, input);
		assert.deepEqual(targets(report, "test:vm"), input === vm ? all : [], input);
		assert.deepEqual(targets(report, "performance-contracts"), []);
		assert.ok(report.fallback.includes("Unknown, build or policy input: " + input));
		if (input !== vm) assert.ok(report.testFiles.includes(testFile));
	}
	const onlyPython = { revision: "python", files: new Map(tree.files)
		.set(published, "run: python " + testFile).set(source, "# python " + testFile) };
	const onlyNode = { revision: "node", files: new Map(tree.files)
		.set(published, "").set(source, "run: node scripts/desktop-smoke/source-run.mjs") };
	assert.deepEqual(targets(analyze(onlyNode, onlyNode, [testFile]), "source-desktop-smoke"), []);
	for (const [base, head] of [[onlyPython, onlyNode], [onlyNode, onlyPython]]) {
		const report = analyze(base, head, [driver]);
		const script = report.recommendations.find(r => r.suite === "desktop-smoke");
		assert.equal(script.revision, "python");
		assert.deepEqual(script.chain, [driver, testFile, published]);
		assert.equal(report.recommendations.find(r => r.suite === "source-desktop-smoke").revision, "node");
	}
});

test("launcher and performance dispatches follow commands in each tree, including pre-POSIX and report-only revisions", () => {
	const launcher = ".github/workflows/launcher-stdio.yml";
	const performance = ".github/workflows/performance.yml";
	const perf = "package/scripts/perf/";
	const owner = src + "core/test-sidecar-owner.py";
	const tree = trackedFiles(launcher, performance, owner, src + "launcher/arguments.integration.test.mjs",
		src + "launcher/windows_process_identity.integration.test.mjs", src + "extractor/headless-installer.integration.test.mjs",
		"package/scripts/test-updater-lifecycle.mjs", perf + "rpc/bench.mjs", perf + "windows/zig_build.py",
		perf + "windows/zig-build.test.mjs", perf + "app/published.mjs", perf + "app/studio.py");
	const old = { revision: "original", files: new Map(tree.files)
		.set(launcher, "run: node --test arguments.integration.test.mjs windows_process_identity.integration.test.mjs\n" +
			"# python3 -u " + owner)
		.set(performance, "run: python3 -B -m unittest discover -s package/scripts/perf/app\n" +
			"if: hashFiles('package/scripts/perf/rpc/bench.mjs')") };
	const initial = analyze(old, old, [launcher]);
	assert.deepEqual(targets(initial, "launcher-arguments"), ["win"]);
	assert.deepEqual(targets(initial, "test:windows-launcher-identity"), ["win"]);
	assert.deepEqual(targets(initial, "posix-sidecar-owner"), []);
	const launch = analyze(old, tree, [launcher]);
	for (const suite of ["posix-sidecar-owner", "core-sidecars"]) assert.deepEqual(targets(launch, suite), ["linux", "macos"]);
	for (const suite of ["test:updater-lifecycle", "headless-installer"]) assert.deepEqual(targets(launch, suite), ["win"]);
	assert.ok(launch.testFiles.includes(owner));
	assert.deepEqual(targets(launch, "spark-kitchen"), []);
	const reportOnly = analyze(old, old, [performance]);
	assert.deepEqual(reportOnly.recommendations.map(r => r.platform + "/" + r.suite), ["linux/performance-contracts"]);
	const report = analyze(old, tree, [performance]);
	assert.deepEqual(targets(report, "performance-contracts"), ["linux", "win"]);
	assert.deepEqual(targets(report, "spark-rpc"), ["macos"]);
	assert.deepEqual(targets(report, "windows-zig"), ["win"]);
	assert.deepEqual(targets(report, "spark-studio"), ["macos"]);
	assert.equal(report.requiredCoverage, "full");
});

test("CEF wrapper key recipes and cache contracts follow only the release jobs consuming the restored build", () => {
	const dir = ".github/actions/cef-wrapper/";
	const key = dir + "key.mjs";
	const action = dir + "action.yml";
	const contract = dir + "cache.test.mjs";
	const recipe = "package/scripts/cef-wrapper-recipe.ts";
	const warmer = ".github/workflows/cef-cache.yml";
	const release = ".github/workflows/release.yml";
	const tree = trackedFiles(key, action, contract, recipe, warmer, release, "package/scripts/test-macos-webview-resources.sh",
		"package/scripts/test-windows-cef-lifecycle.mjs");
	const inactive = { revision: "old", files: new Map(tree.files).set(release, "# uses: ./.github/actions/cef-wrapper") };
	for (const input of [key, contract, recipe, action, warmer]) {
		assert.deepEqual(targets(analyze(inactive, inactive, [input]), "architecture-checks"), []);
		const result = analyze(tree, inactive, [input]);
		assert.deepEqual(targets(result, "architecture-checks"), ["macos", "win"]);
		assert.deepEqual(targets(result, "macos-cef-resources"), ["macos"]);
		assert.deepEqual(targets(result, "test:windows-cef-lifecycle"), ["win"]);
		assert.ok(result.testFiles.includes(contract));
		assert.ok(result.fallback.length);
	}
	const noRead = { revision: "noRead", files: new Map(tree.files).set(contract, 'import "./key.mjs"') };
	assert.deepEqual(targets(analyze(noRead, noRead, [warmer]), "architecture-checks"), []);
	const legacy = { revision: "legacy", files: new Map(tree.files)
		.set(key, 'const hosts = ["macOS-X64", "Windows-ARM64"];')
		.set(action, 'CEF_RECIPE: hashFiles("package/build.ts")\nrun: node "$GITHUB_ACTION_PATH/key.mjs"')
		.set("package/build.ts", "") };
	const proof = analyze(legacy, legacy, ["package/build.ts"]).recommendations.find(r => r.suite === "architecture-checks");
	assert.deepEqual(proof.chain, ["package/build.ts", key, action]);
	assert.deepEqual(targets(analyze(legacy, legacy, [contract]), "architecture-checks"), []);
});

test("manual Windows ASAR comparison suggests the matching native reader fixture without claiming benchmark coverage", () => {
	const bench = "package/scripts/perf/windows/asar.py";
	const suite = "package/scripts/test-windows-ui-native.js";
	const fixture = src + "native/shared/windows_asar_test.cpp";
	const header = src + "native/shared/windows_asar.h";
	const tree = trackedFiles(bench, suite, fixture, header);
	const report = analyze(tree, tree, [bench]);
	assert.deepEqual(targets(report, "test:windows-ui-native"), ["win"]);
	assert.deepEqual(targets(report, "performance-contracts"), []);
	assert.ok(report.fallback.includes("Fixture-only coverage: " + bench));
	assert.deepEqual(report.testFiles, [bench, fixture].sort());
	for (const input of [fixture, header]) assert.ok(analyze(tree, tree, [input]).testFiles.includes(bench));
	for (const missing of [fixture, suite]) {
		const old = { revision: "old", files: new Map(tree.files) };
		old.files.delete(missing);
		assert.deepEqual(targets(analyze(old, old, [bench]), "test:windows-ui-native"), []);
	}
});

test("packaged resource checks use the platform helper and actual release registration", () => {
	const native = src + "native/";
	const workflow = ".github/workflows/release.yml";
	const mac = "package/scripts/test-macos-webview-resources.sh";
	const win = "package/scripts/test-windows-sessions.mjs";
	const cef = "package/scripts/test-windows-cef-lifecycle.mjs";
	const helper = native + "macos/cef_process_helper_mac.cc";
	const shell = "scripts/ci-desktop-shell.mjs";
	const packager = "package/scripts/package-release.js";
	const pin = src + "shared/cef-version.ts";
	const html = native + "shared/webview_html.cpp";
	const wrapper = native + "macos/nativeWrapper.mm";
	const shared = native + "shared/webview_resources_cef.h";
	const old = { revision: "old", files: new Map([[workflow, "# no registrations"], [html, ""], [helper, ""]]) };
	const inactive = { revision: "local", files: new Map([...old.files,
		...trackedFiles(mac, win, cef).files,
		[shell, ""], [packager, ""], [pin, ""], [shared, ""], [wrapper, '#include "../shared/webview_resources_cef.h"'],
		[native + "macos/webview_resources_cef.test.mm", '#include "nativeWrapper.mm"'],
		[workflow, "# run: bash " + mac + "\nif: hashFiles('" + win + "')"],
	]) };
	const shipped = { revision: "release", files: new Map([...inactive.files,
		[workflow, "- name: Resources\n  run: bash " + mac +
			"\n- name: Sessions\n  shell: node ../scripts/ci-desktop-shell.mjs {0} 600\n  run: |\n    node scripts/test-windows-sessions.mjs"],
	]) };
	const reattach = analyze(inactive, shipped, [shell]);
	assert.deepEqual(targets(reattach, "test:windows-sessions"), ["win"]);
	assert.deepEqual(targets(reattach, "test:windows-cef-lifecycle"), []);
	assert.deepEqual(targets(reattach, "macos-cef-resources"), []);
	assert.equal(reattach.recommendations.find(s => s.suite === "test:windows-sessions").revision, "release");
	for (const input of [html, helper, shared, wrapper, pin, mac]) {
		const r = analyze(old, shipped, [input]);
		assert.deepEqual(targets(r, "macos-cef-resources"), ["macos"], input);
		assert.equal(r.recommendations.find(s => s.suite === "macos-cef-resources").revision, "release");
		assert.deepEqual(targets(r, "test:windows-sessions"), []);
		assert.deepEqual(targets(r, "test:windows-cef-lifecycle"), input === pin ? ["win"] : []);
	}
	for (const suite of ["macos-cef-resources", "test:windows-sessions"]) {
		assert.equal(analyze(inactive, shipped, [packager]).recommendations.find(s => s.suite === suite).revision, "release");
		assert.deepEqual(targets(analyze(old, inactive, [workflow]), suite), []);
		for (const [a, b] of [[inactive, shipped], [shipped, inactive]]) {
			const r = analyze(a, b, [workflow]);
			assert.equal(r.recommendations.find(s => s.suite === suite).revision, "release");
			assert.ok(r.fallback.length);
			assert.deepEqual(targets(r, "test:windows-cef-lifecycle"), []);
		}
	}
});

test("compact Spark smoke follows shipped hosts, interpreter bindings and the devkit selector", () => {
	const hop = src + "hop/native/";
	const dir = hop + "compact/";
	const test = "package/scripts/test-spark-compact.mjs";
	const workflow = ".github/workflows/release.yml";
	const shared = ["platform.h", "host.cpp", "interpreter.zig"].map(name => dir + name);
	shared.push(src + "launcher/main.zig", hop + "fixture/compact/main.ts", hop + "spark-treeshake.mjs", hop + "build-target.py", hop + "aot/compile.mjs");
	const native = [
		[dir + "windows.cpp", ["win"]], [dir + "linux.cpp", ["linux"]],
		[dir + "render.cpp", ["linux", "win"]], [dir + "macos.mm", ["macos"]],
	];
	const old = { revision: "old", files: new Map([
		...[...shared, ...native.map(([file]) => file), workflow, test].map(file => [file, ""]),
	]) };
	const shipped = { revision: "release", files: new Map([...old.files,
		[workflow, readFileSync(new URL("../../" + workflow, import.meta.url), "utf8")],
		...trackedFiles(".github/workflows/spark-cross-bundle.yml", "scripts/accept-spark-bundles.mjs").files,
	]) };
	for (const input of [...shared, test, workflow]) {
		assert.deepEqual(targets(analyze(old, old, [input]), "spark-compact"), []);
		const report = analyze(old, shipped, [input]);
		assert.deepEqual(targets(report, "spark-compact"), ["linux", "macos", "win"], input);
		assert.deepEqual(targets(report, "spark-cross-bundle"), ["linux", "macos", "win"], input);
		assert.equal(report.recommendations.find(r => r.suite === "spark-compact").revision, "release");
		assert.ok(report.testFiles.includes(test));
	}
	for (const [input, systems] of native) {
		const report = analyze(shipped, shipped, [input]);
		assert.deepEqual(targets(report, "spark-compact"), systems, input);
		assert.deepEqual(targets(report, "spark-native-build"), systems, input);
	}
});

test("compact template probes follow the devkit driver and only the sources it compiles", () => {
	const workflow = ".github/workflows/release.yml";
	const smoke = "package/scripts/test-spark-compact.mjs";
	const templates = ["spark-bunny", "spark-cursor-bunny", "spark-ui-kitchen-sink", "spark-hello-world"];
	const entries = templates.map(name => "templates/" + name + "/main.ts");
	const assets = templates.flatMap(name => ["view.html", "style.css"].map(file => "templates/" + name + "/" + file));
	const imports = ["templates/spark-bunny/artwork.ts", "templates/spark-cursor-bunny/artwork.ts", "templates/spark-hello-world/cube.ts"];
	const unrelated = ["templates/spark-bunny/electrobun.config.ts", "templates/spark-hello-world/theme.e2e.ts",
		"templates/spark-clouds/main.ts", "templates/spark-clouds/style.css", "templates/spark-clouds/view.html"];
	const current = trackedFiles(workflow, smoke, ...entries);
	for (const file of imports) current.files.set(file, "");
	current.inputPaths = new Set([...assets, ...unrelated]);
	const absent = { ...current, revision: "absent", files: new Map(current.files) };
	absent.files.set(smoke, "// 'spark-bunny'");
	for (const input of [...entries, ...imports, ...assets]) {
		assert.deepEqual(targets(analyze(absent, absent, [input]), "spark-compact"), [], input);
		const report = analyze(absent, current, [input]);
		assert.deepEqual(targets(report, "spark-compact"), ["linux", "macos", "win"], input);
		assert.ok(report.testFiles.includes(smoke), input);
	}
	for (const input of unrelated)
		assert.deepEqual(targets(analyze(current, current, [input]), "spark-compact"), [], input);
	absent.files.set(smoke, current.files.get(smoke));
	absent.files.delete(workflow);
	assert.deepEqual(targets(analyze(absent, absent, entries), "spark-compact"), []);
});

test("independent Spark cross-bundle checks and compact ABI fixture follow their actual drivers", () => {
	const hop = src + "hop/native/";
	const runner = "scripts/accept-spark-bundles.mjs";
	const workflow = ".github/workflows/spark-cross-bundle.yml";
	const smoke = "package/scripts/test-spark-compact.mjs";
	const abi = hop + "compact/host_test.cpp";
	const sdk = hop + "test-build-target.py";
	const current = trackedFiles(workflow, runner, smoke, abi, sdk, hop + "compact/host.cpp");
	const absent = { revision: "absent", files: new Map(current.files) };
	absent.files.set(workflow, "# node scripts/accept-spark-bundles.mjs run");
	absent.files.set(sdk, "");
	for (const input of [workflow, runner, smoke]) {
		assert.deepEqual(targets(analyze(absent, absent, [input]), "spark-cross-bundle"), [], input);
		for (const [before, after] of [[absent, current], [current, absent]]) {
			const r = analyze(before, after, [input]);
			assert.deepEqual(targets(r, "spark-cross-bundle"), ["linux", "macos", "win"], input);
			assert.deepEqual(targets(r, "spark-compact"), [], input);
			assert.equal(r.recommendations.find(x => x.suite === "spark-cross-bundle").revision, current.revision);
		}
	}
	assert.deepEqual(targets(analyze(absent, absent, [abi]), "spark-sdk"), []);
	const report = analyze(current, current, [abi]);
	assert.deepEqual(targets(report, "spark-sdk"), ["linux"]);
	assert.deepEqual(targets(report, "spark-native-build"), []);
	assert.deepEqual(targets(report, "spark-cross-bundle"), []);
	assert.ok(report.testFiles.includes(sdk));
	assert.ok(analyze(current, current, [hop + "compact/host.cpp"]).testFiles.includes(abi));
});

test("Linux Spark idle checks follow the packaged guest and both host modes only in their own revision", () => {
	const hop = src + "hop/native/";
	const dir = hop + "fixture/scene/";
	const check = dir + "check.sh";
	const workflow = ".github/workflows/release.yml";
	const shared = [
		hop + "scene_input.h", hop + "pass_vulkan.h", hop + "vulkan_backend.h", hop + "surfaces.zig",
		hop + "spark-bundle.mjs", hop + "build-target.py", hop + "aot/compile.mjs", hop + "aot/bridge.c",
		src + "native/linux/nativeWrapper.cpp", src + "launcher/main.zig", src + "sdks/hop/index.ts",
		src + "sdks/hop/thunder.ts", src + "browser/hop/build-compiler.mjs", src + "browser/hop/compiler-cli.mjs",
	];
	const old = { revision: "before", files: new Map([
		...shared.map(file => [file, ""]), [workflow, ""], [hop + "main.zig", 'const s = @import("surfaces.zig");'],
		[hop + "platform.cpp", '#include "scene_input.h"\n#include "pass_vulkan.h"\n#include "vulkan_backend.h"'],
		[hop + "thunder.mm", ""], [src + "native/win/nativeWrapper.cpp", ""],
	]) };
	const current = { revision: "after", files: new Map([...old.files,
		[workflow, '  run: ZIG="$PWD/package/vendors/zig/zig" bash ' + check + " package/dist"],
		[check, ""], [dir + "drive.sh", ""], [dir + "main.ts", ""],
	]) };
	for (const input of [...shared, check, dir + "drive.sh", dir + "main.ts", workflow]) {
		const report = analyze(old, current, [input]);
		assert.deepEqual(targets(report, "spark-scene-idle"), ["linux"], input);
		assert.equal(report.recommendations.find(s => s.suite === "spark-scene-idle").revision, "after");
		assert.ok(report.testFiles.includes(check));
		assert.equal(report.requiredCoverage, "full");
	}
	assert.deepEqual(targets(analyze(current, old, [hop + "thunder.mm", src + "native/win/nativeWrapper.cpp"]), "spark-scene-idle"), []);
});

test("standalone Linux CEF resources retain the local script without claiming isolated release coverage", () => {
	const tests = src + "native/linux/tests/";
	const fixture = tests + "cef_resources_test.cpp";
	const script = tests + "run_cef_resources.sh";
	const bridge = src + "native/shared/webview_resources_cef.h";
	const tree = trackedFiles(fixture, script, bridge);
	for (const input of [fixture, bridge]) {
		const result = analyze(tree, tree, [input]);
		assert.ok(result.testFiles.includes(fixture) && result.testFiles.includes(script));
		assert.deepEqual(targets(result, "cef-isolated"), []);
		if (input === fixture) assert.ok(result.fallback.includes("No mapped suite: " + input));
	}
});

function activeCefDecoder() {
	const build = src + "native/linux/tests/build_cef_output.sh";
	const script = trackedFiles(build).files.get(build).replace(/#.*/g, "");
	const matches = [...script.matchAll(/\.\.\/\.\.\/shared\/(cef_viewport_png|cef_output_bytes)_test\.cpp\b/g)];
	assert.equal(matches.length, 1, "expected a single shared decoder test in the Linux build");
	return src + "native/shared/" + matches[0][1];
}

test("isolated CEF probes follow both Linux release trees without selecting unrelated hosts", () => {
	const linux = src + "native/linux/";
	const dir = linux + "tests/";
	const runner = dir + "verify_cef_isolated.sh";
	const docker = dir + "cef_runtime.Dockerfile";
	const workflow = ".github/workflows/release.yml";
	const symbols = "package/scripts/linux-release-symbols.mjs";
	const release = "package/scripts/package-release.js";
	const sources = ["cef_output_fixture.h", "cef_output_test.cpp", "cef_output_wrapper_test.cpp",
		"cef_resources_test.cpp", "build_cef_output.sh", "run_cef_output.sh"].map(name => dir + name);
	const decoder = activeCefDecoder() + "_test.cpp";
	const inputs = [linux + "cef_process_helper_linux.cpp", linux + "cef_loader.cpp", linux + "nativeWrapper.cpp",
		linux + "global_shortcuts.cpp", src + "native/shared/webview_html.cpp", src + "shared/cef-version.ts",
		src + "shared/build-dependencies.ts", src + "shared/linux-wrapper-build.ts", "package/scripts/verify-linux-elf-abi.js"];
	const old = { revision: "local", files: new Map([...trackedFiles(...sources, decoder).files,
		...inputs.map(file => [file, ""]), [symbols, ""], [release, 'import "./linux-release-symbols.mjs"'],
		["package/build.ts", ""], [workflow, "# bash " + runner],
	]) };
	const active = { revision: "release", inputPaths: new Set([docker]), files: new Map([...old.files,
		[runner, ""], [workflow, "- name: Verify CEF\n  run: bash " + runner + " package/dist"],
	]) };
	for (const input of [...sources, decoder, runner, docker, ...inputs, workflow, release, symbols, "package/build.ts"]) {
		assert.deepEqual(targets(analyze(old, old, [input]), "cef-isolated"), [], input);
		for (const [a, b] of [[old, active], [active, old]]) {
			const result = analyze(a, b, [input]);
			assert.deepEqual(targets(result, "cef-isolated"), ["linux"], input);
			assert.equal(result.recommendations.find(s => s.suite === "cef-isolated").revision, "release");
			assert.ok(result.testFiles.includes(runner), input);
			assert.equal(result.requiredCoverage, "full");
			if ([...sources, decoder, runner, docker].includes(input)) {
				assert.ok(result.fallback.length, input);
				assert.deepEqual(result.recommendations.map(s => s.suite), ["cef-isolated"], input);
			}
		}
	}
	const local = { ...active, files: new Map(active.files).set(workflow, "if: hashFiles('" + runner + "')") };
	assert.deepEqual(targets(analyze(local, local, [workflow]), "cef-isolated"), []);
});

test("the Linux CEF compiler selects only the decoder named in each revision", () => {
	const build = src + "native/linux/tests/build_cef_output.sh";
	const runner = src + "native/linux/tests/verify_cef_isolated.sh";
	const previous = "cef_viewport_png";
	const expanded = "cef_output_bytes";
	const file = name => src + "native/shared/" + name;
	const files = new Map([[runner, 'bash "$here/build_cef_output.sh"']]);
	for (const name of [previous, expanded]) {
		files.set(file(name + ".h"), "");
		files.set(file(name + "_test.cpp"), '#include "' + name + '.h"');
	}
	function revision(name, dormant) {
		const unused = "../../shared/" + dormant + "_test.cpp";
		return { revision: name, files: new Map(files).set(build, [
			"# c++ " + unused, "echo " + unused, '"${CXX:-c++}" -std=c++17 -UNDEBUG \\',
			"  ../../shared/" + name + '_test.cpp -o "$out/decoder"',
		].join("\n")) };
	}
	const old = revision(previous, expanded);
	const current = revision(expanded, previous);
	for (const [active, inactive] of [[old, current], [current, old]]) {
		const probe = file(active.revision + "_test.cpp");
		for (const input of [probe, file(active.revision + ".h")]) {
			assert.deepEqual(analyze(inactive, inactive, [input]).recommendations, []);
			for (const [a, b] of [[active, inactive], [inactive, active]]) {
				const result = analyze(a, b, [input]);
				assert.deepEqual(result.recommendations.map(r => r.suite), ["cef-isolated"]);
				const [hit] = result.recommendations;
				assert.equal(hit.platform, "linux");
				assert.equal(hit.revision, active.revision);
				assert.deepEqual(hit.chain, [...new Set([input, probe, build, runner])]);
				assert.ok(result.testFiles.includes(probe));
				assert.ok(result.fallback.length);
				assert.equal(result.requiredCoverage, "full");
			}
		}
	}
});

test("the shared PDF fixture reaches only CEF GUI checks that include it", () => {
	const native = src + "native/";
	const dir = native + "linux/tests/";
	const pdf = native + "shared/cef_output_pdf_fixture.h";
	const build = dir + "build_cef_output.sh";
	const runner = dir + "verify_cef_isolated.sh";
	const mac = "package/scripts/test-macos-webview-resources.sh";
	const win = "package/scripts/test-windows-cef-lifecycle.mjs";
	const lifecycle = native + "shared/windows_cef_lifecycle_test.cpp";
	const sources = trackedFiles(build, runner, mac, win, lifecycle);
	sources.files.set(pdf, "");
	const owners = [
		["linux", "cef-isolated", "../../shared/", dir + "cef_output_test.cpp", build, runner],
		["linux", "cef-isolated", "../../shared/", dir + "cef_output_wrapper_test.cpp", build, runner],
		["macos", "macos-cef-resources", "../shared/", native + "macos/webview_resources_cef.test.mm", mac],
		["win", "test:windows-cef-lifecycle", "", native + "shared/windows_cef_output_test.h", lifecycle, win],
	];
	assert.deepEqual(analyze(sources, sources, [pdf]).recommendations, []);
	const combined = { revision: "all", files: new Map(sources.files) };
	for (const [platform, suite, prefix, owner, ...chain] of owners) {
		const include = '#include "' + prefix + 'cef_output_pdf_fixture.h"';
		const tree = { revision: owner, files: new Map(sources.files).set(owner, include) };
		combined.files.set(owner, include);
		for (const [a, b] of [[sources, tree], [tree, sources]]) {
			const report = analyze(a, b, [pdf]);
			assert.deepEqual(report.recommendations, [{ platform, suite, revision: owner, chain: [pdf, owner, ...chain] }]);
			assert.ok(report.fallback.length);
			assert.equal(report.requiredCoverage, "full");
		}
	}
	assert.deepEqual(analyze(combined, combined, [pdf]).recommendations.map(r => r.suite),
		["cef-isolated", "macos-cef-resources", "test:windows-cef-lifecycle"]);
});

test("shared output decoding reaches the Linux, Windows and macOS CEF fixtures", () => {
	const native = src + "native/";
	const decoder = activeCefDecoder() + ".h";
	const output = native + "shared/windows_cef_output_test.h";
	const tree = trackedFiles(decoder, output, native + "shared/webview_output_cef.h",
		native + "linux/nativeWrapper.cpp", native + "win/nativeWrapper.cpp", native + "macos/nativeWrapper.mm",
		native + "macos/webview_resources_cef.test.mm", native + "shared/windows_cef_lifecycle_test.cpp",
		"package/scripts/test-windows-cef-lifecycle.mjs", "package/scripts/test-macos-webview-resources.sh");
	tree.files.set(native + "linux/tests/verify_cef_isolated.sh", "");
	const all = analyze(tree, tree, [decoder]);
	for (const [platform, suite] of [["linux", "cef-isolated"], ["win", "test:windows-cef-lifecycle"], ["macos", "macos-cef-resources"]]) {
		assert.deepEqual(targets(all, suite), [platform]);
	}
	assert.ok(all.fallback.length);
	const win = analyze(tree, tree, [output]);
	assert.deepEqual(targets(win, "test:windows-cef-lifecycle"), ["win"]);
	assert.deepEqual(targets(win, "macos-cef-resources"), []);
	assert.deepEqual(targets(win, "cef-isolated"), []);
});

test("the Linux CEF VM command follows Kitchen, owner headers and the runner contract without widening the VM matrix", () => {
	const harness = "package/scripts/test-linux-cef-lifecycle.mjs";
	const unit = "package/scripts/test-linux-cef-lifecycle.test.mjs";
	const releaseTests = "package/scripts/check-release.ts";
	const vm = "package/scripts/test-vm.ts";
	const kitchen = "kitchen/src/tests/macos-cef.test.ts";
	const framework = "kitchen/src/test-framework/types.ts";
	const linux = src + "native/linux/";
	const old = { revision: "old", files: new Map([
		[vm, ""], [framework, ""], [kitchen, 'import "../test-framework/types"'],
		[linux + "nativeWrapper.cpp", '#include "cef_deferred_close.h"\n#include "x11_parent_connection.h"'],
		[linux + "cef_deferred_close.h", ""], [linux + "x11_parent_connection.h", ""],
	]) };
	const current = { revision: "current", files: new Map([...old.files,
		[harness, ""], [unit, 'import "./test-linux-cef-lifecycle.mjs"'],
		[releaseTests, 'args: ["--test", "scripts/test-linux-cef-lifecycle.test.mjs"]'],
		[vm, 'args: ["scripts/test-linux-cef-lifecycle.mjs"]'],
	]) };
	for (const input of [harness, kitchen, framework, linux + "cef_deferred_close.h", linux + "x11_parent_connection.h"]) {
		const result = analyze(old, current, [input]);
		assert.deepEqual(targets(result, "linux-cef-lifecycle"), ["linux"], input);
		assert.equal(result.recommendations.find(s => s.suite === "linux-cef-lifecycle").revision, "current");
		assert.ok(result.testFiles.includes(harness) && result.testFiles.includes(vm));
		assert.deepEqual(targets(result, "test:vm"), ["linux"]);
		assert.equal(result.advisoryOnly, true);
	}
	assert.ok(analyze(old, current, [harness]).testFiles.includes(unit));
	assert.ok(analyze(old, current, [releaseTests]).testFiles.includes(unit));
	assert.deepEqual(targets(analyze(old, current, [unit]), "dev:test"), ["linux", "macos", "win"]);
	assert.deepEqual(targets(analyze(old, old, [kitchen]), "linux-cef-lifecycle"), []);
});

test("a shared macOS file URL change reaches both private pasteboard and file drop regressions", () => {
	const mac = src + "native/macos/";
	const scripts = "package/scripts/";
	const header = mac + "local_file_url.h";
	const fixtures = ["clipboard.test.mm", "text_drag.test.mm"].map(name => mac + name);
	const commands = ["test-macos-clipboard.sh", "test-macos-text-drag.sh"].map(name => scripts + name);
	const files = [header, ...fixtures, ...commands, scripts + "test-macos-native.mjs",
		...["file_drag.h", "text_drag.h", "clipboard.h", "nativeWrapper.mm"].map(name => mac + name)];
	const tree = { revision: "current", files: new Map(files.map(file =>
		[file, readFileSync(new URL("../../" + file, import.meta.url), "utf8")])) };
	const report = analyze(tree, tree, [header]);
	assert.deepEqual(targets(report, "test:macos-native"), ["macos"]);
	for (const input of [...fixtures, ...commands]) assert.ok(report.testFiles.includes(input), input);
	assert.deepEqual(targets(report, "test:vm"), ["macos"]);
	assert.equal(report.requiredCoverage, "full");
});

test("template source dependencies trigger local contracts as well as published acceptance", () => {
	const sdk = src + "sdks/zig/electrobun.zig";
	const entry = "templates/zig-ui/src/zig/main.zig";
	const fixture = "templates/template-manifests.test.ts";
	const tree = { revision: "example", files: new Map([
		[sdk, ""], [entry, 'const eb = @import("electrobun");'], [fixture, ""],
	]) };
	const change = analyze(tree, tree, [sdk]);
	assert.deepEqual(targets(change, "test:templates"), ["linux", "macos", "win"]);
	assert.deepEqual(targets(change, "template-acceptance"), ["linux", "macos", "win"]);
	assert.deepEqual(targets(analyze(tree, tree, [fixture]), "test:templates"), ["linux", "macos", "win"]);
});

test("WebGPU template ownership checks follow staged inputs only where the bindings runner launches them", () => {
	const runner = "package/scripts/test-wgpu-templates.mjs";
	const contract = "package/scripts/test-wgpu-templates.test.mjs";
	const bindings = "package/scripts/test-updater-bindings.mjs";
	const sources = [
		"templates/go-maze-wgpu/src/go/main.go", "templates/go-maze-wgpu/src/go/renderer_test.go",
		"templates/go-maze-wgpu/src/go/internal/wgpuprobe/probe.go", "templates/rust-flock-wgpu/build.rs",
		"templates/rust-flock-wgpu/src/main.rs", "templates/zig-wgpu/src/zig/main.zig",
	];
	const manifests = ["templates/go-maze-wgpu/go.mod", "templates/rust-flock-wgpu/Cargo.toml",
		"templates/rust-flock-wgpu/Cargo.lock"];
	const unrelated = ["templates/go-maze-wgpu/src/mainview/index.ts", "templates/zig-ui/src/zig/main.zig",
		"templates/other/src/main.rs", "templates/other/src/go/main.go", "templates/other/build.rs"];
	const current = trackedFiles(runner, contract, bindings, ...sources);
	current.inputPaths = new Set(manifests);
	for (const file of unrelated) current.files.set(file, "");
	const goSource = src + "sdks/go/window_state.go";
	current.files.set(goSource, "");
	assert.ok(analyze(current, current, [goSource]).testFiles.includes(runner));
	assert.deepEqual(targets(analyze(current, current, [runner]), "test:updater-unit"), ["linux", "macos", "win"]);
	const before = { ...current, revision: "before", files: new Map(current.files).set(bindings, "") };
	for (const input of [...sources, ...manifests]) {
		for (const [base, head] of [[before, current], [current, before]]) {
			const result = analyze(base, head, [input]);
			assert.deepEqual(targets(result, "test:updater-unit"), ["linux", "macos", "win"], input);
			const hit = result.recommendations.find(item => item.suite === "test:updater-unit");
			assert.equal(hit.revision, current.revision);
			assert.deepEqual(hit.chain, [input, runner, bindings]);
			assert.ok(result.testFiles.includes(contract));
			assert.deepEqual(targets(result, "test:templates"), ["linux", "macos", "win"]);
		}
	}
	for (const input of unrelated) {
		const result = analyze(current, current, [input]);
		assert.deepEqual(targets(result, "test:updater-unit"), [], input);
		assert.ok(!result.testFiles.includes(contract));
	}
});

test("a release over 500 paths keeps full fallback and both revisions' evidence beyond the cutoff", () => {
	const common = Array.from({ length: 500 }, (_, i) => "templates/fixture/module-" + i + ".ts");
	const files = new Map(common.map(file => [file, ""]));
	const removed = src + "native/shared/old.h";
	const added = src + "native/shared/new.h";
	const bridge = src + "native/shared/bridge.h";
	const oldWrapper = src + "native/linux/nativeWrapper.cpp";
	const newWrapper = src + "native/macos/nativeWrapper.mm";
	const base = { revision: "before", files: new Map(files).set(removed, "")
		.set(bridge, '#include "old.h"').set(oldWrapper, '#include "../shared/bridge.h"') };
	const head = { revision: "after", files: new Map(files).set(added, "")
		.set(bridge, "").set(newWrapper, '#include "../shared/new.h"')
		.set(src + "native/win/nativeWrapper.cpp", '#include "../shared/bridge.h"') };
	assert.deepEqual(analyze(base, head, common).fallback, []);
	const changed = [...common, removed, added];
	const r = analyze(base, head, changed);
	assert.equal(r.advisoryOnly, true);
	assert.equal(r.requiredCoverage, "full");
	assert.deepEqual(r.fallback, ["Empty or large diff. Retain full coverage."]);
	assert.deepEqual(targets(r, "test:vm"), ["linux", "macos"], "never join the old and new halves of a path");
	const before = r.recommendations.find(s => s.suite === "test:vm" && s.platform === "linux");
	const after = r.recommendations.find(s => s.suite === "test:vm" && s.platform === "macos");
	assert.deepEqual([before.revision, before.chain], ["before", [removed, bridge, oldWrapper]]);
	assert.deepEqual([after.revision, after.chain], ["after", [added, newWrapper]]);
	const union = new Set();
	for (const batch of [common, [removed, added]]) {
		for (const { platform, suite } of analyze(base, head, batch).recommendations) union.add(platform + "/" + suite);
	}
	assert.deepEqual(new Set(r.recommendations.map(s => s.platform + "/" + s.suite)), union);
});

test("packaged WebView measurements follow workload and kit inputs without claiming offline or release coverage", () => {
	const perf = "package/scripts/perf/";
	const web = perf + "webview/";
	const fixture = web + "fixture/";
	const driver = web + "paired.py";
	const contract = web + "test_paired.py";
	const bundles = web + "bundles.py";
	const workflow = ".github/workflows/webview-performance.yml";
	const report = ".github/workflows/performance.yml";
	const stage = perf + "app/published.mjs";
	const verify = "package/scripts/verify-architecture-devkit.mjs";
	const workload = ["main.ts", "view.ts", "electrobun.config.ts", "view.html"].map(name => fixture + name);
	const tree = trackedFiles(workflow, report, driver, contract, bundles, stage, verify, ...workload.slice(0, 3));
	tree.inputPaths = new Set([workload[3], ".github/actions/install-hutch/action.yml"]);
	const runtime = ["launcher/main.zig", "core/main.zig", "native/linux/nativeWrapper.cpp"].map(f => src + f);
	const main = src + "sdks/main/index.ts";
	const view = src + "browser/index.ts";
	for (const file of [...runtime, main, view, src + "ui-core/src/host/electrobun.zig"]) tree.files.set(file, "");
	tree.files.set("templates/template-manifests.test.ts", 'read("main.ts"); read("electrobun.config.ts")');
	for (const chain of [...workload.map(file => [file, bundles, driver]), ...runtime.map(file => [file, driver]),
		[main, workload[0], bundles, driver], [view, workload[1], bundles, driver], [verify, stage, driver],
		[".github/actions/install-hutch/action.yml", driver]]) {
		const r = analyze(tree, tree, [chain[0]]);
		assert.deepEqual(targets(r, "webview-performance"), ["linux"]);
		assert.deepEqual(r.recommendations.find(item => item.suite === "webview-performance").chain, chain);
		assert.ok(r.testFiles.includes(driver) && !r.testFiles.includes(contract));
		if (workload.includes(chain[0])) {
			assert.equal(r.recommendations.length, 1, chain[0]);
			assert.ok(r.fallback.length && r.advisoryOnly);
			assert.equal(r.requiredCoverage, "full");
		}
	}
	const dispatch = analyze(tree, tree, [workflow]);
	assert.deepEqual(dispatch.recommendations.map(item => item.suite), ["webview-performance"]);
	assert.deepEqual(dispatch.testFiles, [driver, contract]);
	const reportOnly = analyze(tree, tree, [report]);
	assert.deepEqual(targets(reportOnly, "webview-performance"), []);
	assert.ok(reportOnly.testFiles.includes(contract));
	assert.deepEqual(targets(analyze(tree, tree, [src + "ui-core/src/host/electrobun.zig"]), "webview-performance"), []);
});

test("WebView Python imports follow dispatch and offline discovery separately on both revisions", () => {
	const perf = "package/scripts/perf/";
	const web = perf + "webview/";
	const app = perf + "app/";
	const workflow = ".github/workflows/webview-performance.yml";
	const report = ".github/workflows/performance.yml";
	const driver = web + "paired.py";
	const contract = web + "test_paired.py";
	const shared = [app + "studio.py", app + "linux.py", app + "metal.py"];
	const modules = [web + "bundles.py", web + "tree.py", driver, contract, ...shared];
	const active = trackedFiles(workflow, report, ...modules);
	const inactive = { revision: "local", files: new Map(active.files) };
	for (const file of [workflow, report]) inactive.files.set(file, active.files.get(file).replace(/^/gm, "# "));
	for (const input of modules) {
		assert.deepEqual(targets(analyze(inactive, inactive, [input]), "webview-performance"), []);
		for (const [base, head] of [[active, inactive], [inactive, active]]) {
			const result = analyze(base, head, [input]);
			for (const suite of ["webview-performance", "performance-contracts"]) {
				assert.deepEqual(targets(result, suite), ["linux"], input);
				assert.equal(result.recommendations.find(r => r.suite === suite).revision, active.revision);
			}
			assert.ok(result.testFiles.includes(contract), input);
		}
	}
	const offline = { revision: "report", files: new Map(active.files) };
	offline.files.delete(workflow);
	assert.deepEqual(analyze(offline, offline, [driver]).recommendations.map(r => r.suite), ["performance-contracts"]);
	const manual = { revision: "manual", files: new Map(active.files) };
	manual.files.delete(report);
	assert.deepEqual(analyze(manual, manual, [driver]).recommendations.map(r => r.suite), ["webview-performance"]);
	for (const key of [perf + "run.mjs", app + "editor/main.ts", app + "input/driver.m", app + "windows.py",
		"templates/spark-ui-kitchen-sink/view.html", src + "hop/native/main.zig", src + "native/win/nativeWrapper.cpp"]) {
		active.files.set(key, "");
		const result = analyze(active, active, [key]);
		assert.deepEqual(targets(result, "webview-performance"), [], key);
		assert.ok(!result.testFiles.includes(contract), key);
	}
});

test("Studio follows packaged code and workload files while keeping driver changes on their native hosts", () => {
	const perf = "package/scripts/perf/";
	const app = perf + "app/";
	const entry = app + "studio.py";
	const old = { revision: "old", files: new Map([
		[entry, ""], [app + "input/driver.m", ""], [app + "metal.py", ""],
		[perf + "history.mjs", ""], [perf + "run.mjs", 'import "./history.mjs";'],
		[src + "hop/native/spark-bundle.mjs", ""], [src + "core/main.zig", ""],
	]), inputPaths: new Set(["templates/spark-ui-kitchen-sink/view.html", app + "editor/style.css"]) };
	const tree = { revision: "desktop", files: new Map([...old.files,
		[app + "published.mjs", 'import "../../verify-architecture-devkit.mjs";'],
		["package/scripts/verify-architecture-devkit.mjs", ""], [app + "input/main.ts", ""],
		[app + "linux.py", ""], [app + "windows.py", ""], [app + "windows_driver.cpp", ""],
		[app + "windows_test.py", ""], [app + "test_linux.py", ""], [app + "test_desktop.py", ""],
		[src + "native/win/nativeWrapper.cpp", '#include "view.h"'], [src + "native/win/view.h", ""],
		[src + "hop/native/component_linux.cpp", ""], [src + "hop/native/presenter.mm", ""],
		[src + "hop/native/thunder.mm", '#include "fullscreen.mm"'], [src + "hop/native/fullscreen.mm", ""],
	]), inputPaths: new Set([...old.inputPaths, ".github/workflows/performance.yml", app + "input/view.html"]) };
	for (const file of [entry, app + "input/main.ts", ...tree.inputPaths, perf + "history.mjs",
		src + "core/main.zig", src + "hop/native/spark-bundle.mjs", "package/scripts/verify-architecture-devkit.mjs"]) {
		const result = analyze(old, tree, [file]);
		assert.deepEqual(targets(result, "spark-studio"), ["linux", "macos", "win"], file);
		assert.equal(result.recommendations.find(s => s.suite === "spark-studio" && s.platform === "win").revision, "desktop");
	}
	assert.deepEqual(targets(analyze(old, old, [entry]), "spark-studio"), ["macos"]);
	for (const [file, target] of [
		[app + "windows_driver.cpp", "win"], [app + "linux.py", "linux"], [app + "input/driver.m", "macos"],
		[src + "native/win/view.h", "win"], [src + "hop/native/component_linux.cpp", "linux"],
		[src + "hop/native/presenter.mm", "macos"],
		[src + "hop/native/fullscreen.mm", "macos"],
	]) {
		assert.deepEqual(targets(analyze(tree, tree, [file]), "spark-studio"), [target], file);
	}
	const change = analyze(tree, tree, [app + "windows_driver.cpp", app + "linux.py"]);
	assert.deepEqual(targets(change, "spark-studio"), ["linux", "win"]);
	assert.ok(change.testFiles.includes(app + "windows_test.py") && change.testFiles.includes(app + "test_linux.py"));
	assert.deepEqual(targets(change, "performance-contracts"), ["linux", "win"]);
	assert.ok(change.fallback.length);
});

test("scene checks follow the host compositor, include path and CPU benchmark on Linux and Windows", () => {
	const perf = "package/scripts/perf/";
	const native = src + "hop/native/";
	const tree = { revision: "scene", files: new Map([
		[native + "scene_input.h", '#include "scene_slot.h"'], [native + "scene_slot.h", ""],
		[native + "pass_presenter.h", ""], [native + "platform.cpp", '#include "pass_presenter.h"'],
		[native + "presenter.zig", ""], [perf + "scene/scene.cpp", '#include "pass_presenter.h"\n#include "scene_input.h"'],
		[perf + "scene/bench.mjs", 'import "./summary.mjs";'], [perf + "scene/summary.mjs", ""],
		[perf + "run.mjs", ""], [perf + "scene/summary.test.mjs", 'import "./summary.mjs";'],
	]), inputPaths: new Set([".github/actions/spark-scene/action.yml", ".github/workflows/spark-host.yml"]) };
	for (const input of [...tree.files.keys(), ...tree.inputPaths]) {
		const result = analyze(tree, tree, [input]);
		assert.deepEqual(targets(result, "spark-host"), ["linux", "win"], input);
		assert.deepEqual(targets(result, "spark-scene"), ["linux", "win"], input);
	}
	const nested = analyze(tree, tree, [native + "scene_slot.h"]);
	assert.deepEqual(nested.recommendations.find(r => r.suite === "spark-scene").chain, [
		native + "scene_slot.h", native + "scene_input.h", perf + "scene/scene.cpp", perf + "scene/bench.mjs",
	]);
});

test("the portable binding benchmark and Linux guest string check track their own inputs", () => {
	const native = src + "hop/native/";
	const perf = "package/scripts/perf/";
	const guest = native + "guest_string.zig";
	const reactive = src + "ui-core/src/reactive.zig";
	const host = native + "test-linux.sh";
	const harness = perf + "bindings/bench.mjs";
	const fixture = perf + "bindings/bench.zig";
	const contract = perf + "bindings/bench.test.mjs";
	const root = src + "ui-core/src/root.zig";
	const old = { revision: "old", files: new Map([[host, ""], [perf + "run.mjs", ""], [reactive, ""]]) };
	const current = { revision: "new", files: new Map([...old.files, [guest, ""],
		[host, '"$ZIG" test guest_string.zig\n"$ZIG" test -Melectrobun_ui=../../ui-core/src/root.zig'],
		[root, ""], [native + "root.zig", ""], [harness, ""], [fixture, ""], [contract, 'import "./bench.mjs"'],
		[perf + "rpc/bench.mjs", ""], [perf + "rpc/bench.test.mjs", 'import "./bench.mjs"'],
		[reactive, 'const table = @import("table.zig");'], [src + "ui-core/src/table.zig", ""],
	]) };
	for (const [base, head] of [[old, current], [current, old]]) {
		for (const input of [guest, reactive, src + "ui-core/src/table.zig", perf + "run.mjs", harness, fixture, contract]) {
			const result = analyze(base, head, [input]);
			assert.deepEqual(targets(result, "spark-binding-benchmark"), ["linux", "macos", "win"], input);
			const trace = result.recommendations.find(s => s.suite === "spark-binding-benchmark");
			assert.equal(trace.revision, "new");
			if (input === guest || input === reactive) assert.deepEqual(trace.chain, [input, fixture, harness]);
			assert.ok(result.testFiles.includes(contract));
			assert.deepEqual(targets(result, "spark-host"), input === guest ? ["linux"] : []);
			assert.equal(result.requiredCoverage, "full");
			assert.equal(result.advisoryOnly, true);
		}
	}
	assert.deepEqual(targets(analyze(old, old, [reactive]), "spark-binding-benchmark"), []);
	assert.deepEqual(targets(analyze(old, current, [root]), "spark-host"), ["linux"]);
	assert.deepEqual(targets(analyze(old, current, [native + "root.zig"]), "spark-host"), []);
	assert.deepEqual(targets(analyze(old, current, [harness]), "spark-rpc"), []);
	const rpc = analyze(old, current, [perf + "rpc/bench.mjs"]);
	assert.deepEqual(targets(rpc, "spark-binding-benchmark"), []);
	assert.ok(rpc.testFiles.includes(perf + "rpc/bench.test.mjs"));
});

test("the Apple Silicon update fixture uses the staged kit, two drivers and a scratch host and installer", () => {
	const runner = "package/scripts/test-spark-updates-macos.mjs";
	const workflow = ".github/workflows/release.yml";
	const host = src + "hop/native/";
	const inputs = [workflow, runner, "package/scripts/spark-updates-test.zig", "package/scripts/spark-updates-test.mm",
		"package/scripts/stage-spark-shaders.mjs", host + "managed_updates_macos.h", host + "managed_updates.zig",
		host + "main.zig", host + "aot/bridge.c", host + "spark-bundle.mjs", src + "core/updater.zig",
		src + "native/macos/nativeWrapper.mm", src + "launcher/main.zig", src + "extractor/main.zig",
		src + "core/updater_transport.zig", src + "extractor/prepare_update_http.zig",
		src + "extractor/macos_uninstall_prompt.m", src + "extractor/update_snapshot_space.c",
		src + "sdks/hop/thunder.ts", src + "sdks/zig/thunder.zig", src + "ui-core/src/render/ui.wgsl"];
	const current = trackedFiles(...inputs, host + "thunder.mm", src + "browser/hop/build-compiler.mjs",
		src + "browser/hop/sdk-files.js");
	const unrelated = ["other/main.zig", "other/main.ts", "other/thunder.mm", src + "native/win/nativeWrapper.cpp"];
	for (const file of unrelated) current.files.set(file, "");
	const earlier = { revision: "old", files: new Map(current.files) };
	earlier.files.delete(runner);
	for (const input of inputs) {
		assert.deepEqual(targets(analyze(earlier, earlier, [input]), "spark-managed-updates"), []);
		const result = analyze(current, earlier, [input]);
		assert.deepEqual(targets(result, "spark-managed-updates"), ["macos"], input);
		const proof = result.recommendations.find(r => r.suite === "spark-managed-updates");
		assert.equal(proof.revision, current.revision);
		assert.equal(proof.chain.at(-1), runner);
		assert.ok(result.testFiles.includes(runner));
		assert.equal(result.requiredCoverage, "full");
	}
	for (const file of unrelated) assert.deepEqual(targets(analyze(current, current, [file]), "spark-managed-updates"), [], file);
	const unregistered = { ...current, files: new Map(current.files).set(workflow, "# node " + runner) };
	assert.deepEqual(targets(analyze(unregistered, unregistered, [workflow]), "spark-managed-updates"), []);
});

test("AppKit and GTK menu and overlay checks follow the revision's native runner commands", () => {
	const dir = src + "hop/native/";
	const linux = dir + "test-linux.sh";
	const gtk = dir + "test-managed-updates-linux.sh";
	const mac = dir + "test-macos-presenters.sh";
	const parser = src + "native/shared/json_menu_parser.h";
	const popup = dir + "managed_updates_linux_test.cpp";
	const checks = [
		["spark-metal-presenters", "macos", dir + "managed_updates_macos.h", dir + "managed_updates_macos_test.mm", mac],
		["spark-metal-presenters", "macos", dir + "pointer_passthrough.h", dir + "pointer_passthrough_macos_test.mm", mac],
		["spark-host", "linux", dir + "managed_updates_linux.h", popup, gtk, linux],
		["spark-host", "linux", parser, popup, gtk, linux],
		["spark-host", "linux", dir + "managed_updates.zig", dir + "managed_updates_test.zig", linux],
	];
	const workflow = ".github/workflows/release.yml";
	const current = trackedFiles(workflow, ...new Set(checks.flatMap(check => check.slice(2))));
	const release = analyze(current, current, [workflow]);
	for (const runner of [mac, linux]) assert.ok(release.testFiles.includes(runner), runner);
	const old = { revision: "old", files: new Map(current.files)
		.set(linux, "# sh test-managed-updates-linux.sh").set(mac, "# managed_updates_macos_test") };
	for (const [suite, target, ...chain] of checks) {
		assert.deepEqual(targets(analyze(old, old, [chain[0]]), suite), []);
		const report = analyze(old, current, [chain[0]]);
		assert.deepEqual(targets(report, suite), [target]);
		assert.deepEqual(report.recommendations.find(r => r.suite === suite).chain, chain);
	}
});

test("Spark scene tests follow source and recompiled Remix inputs without matching arbitrary main or artwork files", () => {
	const tab = "templates/test-tab-browser.mjs";
	const kitchen = "scripts/test-spark-kitchen.mjs";
	const cursor = "templates/test-cursor-bunny.mjs";
	const radiance = "templates/test-radiance.mjs";
	const build = src + "browser/hop/build.mjs";
	const sdk = src + "sdks/hop/thunder.ts";
	const workflow = ".github/workflows/release.yml";
	const cases = [
		["multitab-browser", tab], ["wgpu-babylon", "templates/test-hop-3d.mjs"], ["wgpu-threejs", "templates/test-hop-3d.mjs"],
		...["drift-belt", "moonfall", "rally-club", "prism-break", "light-garden", "cursor-bunny"]
			.map(name => [name, "templates/test-" + name + ".mjs"]),
	];
	const runners = [...new Set(cases.map(([, runner]) => runner)), radiance];
	const tree = trackedFiles(workflow, kitchen, build, sdk, ...runners);
	for (const [slug] of cases) for (const name of ["main.ts", "artwork.ts"]) tree.files.set("templates/spark-" + slug + "/" + name, "");
	for (const [slug, runner] of cases) {
		for (const name of ["main.ts", "artwork.ts"]) {
			const file = "templates/spark-" + slug + "/" + name;
			const report = analyze(tree, tree, [file]);
			const expected = slug === "light-garden" && name === "artwork.ts" ? [runner, radiance] : [runner];
			assert.deepEqual(report.testFiles.filter(path => runners.includes(path)), expected, file);
			assert.deepEqual(targets(report, runner === cursor ? "spark-sdk" : "spark-bindings"), ["linux"]);
			assert.equal(report.testFiles.includes(kitchen), runner === tab);
		}
	}
	assert.ok(analyze(tree, tree, [build]).testFiles.includes(cursor));
	for (const input of [sdk, workflow]) {
		const changes = analyze(tree, tree, [input]).testFiles;
		for (const runner of runners) assert.equal(changes.includes(runner), runner !== radiance || input === workflow, runner);
	}
});

test("native fuel follows the revision's selected template sources, staged compiler and copied Zig project", () => {
	const dir = "scripts/spark-template-fuel/";
	const runner = dir + "test.mjs";
	const artwork = "templates/spark-multitab-browser/artwork.ts";
	const controls = "templates/spark-moonfall/controls.ts";
	const unused = "templates/spark-wgpu-threejs/main.ts";
	const resources = [dir + "build.zig", dir + "meter.zig", src + "hop/native/build-target.py",
		src + "sdks/zig/thunder.zig", src + "sdks/hop/index.ts", src + "browser/hop/compiler.js", ".github/workflows/release.yml"];
	const tree = trackedFiles(runner, ...resources);
	const manifest = src + "hop/native/build.zig.zon";
	tree.inputPaths = new Set([manifest]);
	const excluded = [unused, "other/build.zig", "other/artwork.ts", "templates/spark-moonfall/test/helpers.ts",
		"templates/spark-moonfall/main.test.ts", "templates/spark-moonfall/electrobun.config.ts"];
	for (const file of [artwork, controls, ...excluded]) tree.files.set(file, "");
	for (const file of [artwork, controls, manifest, runner, ...resources]) {
		const result = analyze(tree, tree, [file]);
		assert.ok(result.testFiles.includes(runner), file);
		assert.deepEqual(targets(result, "spark-sdk"), ["linux"]);
	}
	for (const file of excluded) assert.ok(!analyze(tree, tree, [file]).testFiles.includes(runner), file);
	const older = { revision: "old", files: new Map(tree.files).set(runner, 'const slugs = ["wgpu-threejs"];') };
	for (const [base, head] of [[tree, older], [older, tree]]) {
		const reason = analyze(base, head, [unused]).recommendations.find(r => r.suite === "spark-sdk");
		assert.equal(reason.revision, "old");
	}
	const unknown = { revision: "dynamic", files: new Map(tree.files).set(runner, "const slugs = discover();") };
	const report = analyze(unknown, unknown, [unused]);
	assert.ok(report.testFiles.includes(runner));
	assert.ok(report.fallback.some(s => s.includes("Unresolved Spark fuel")));
	assert.equal(report.requiredCoverage, "full");
});

test("scene input ownership follows the native index test, wakeup fixture, SDK and Clouds guest", () => {
	const native = src + "hop/native/";
	const host = native + "test-linux.sh";
	const header = native + "scene_input.h";
	const indexed = native + "indexed_test.cpp";
	const fixture = "package/scripts/perf/scene/scene.cpp";
	const bindings = src + "browser/hop/test-bindings.mjs";
	const templates = "templates/test-hop.mjs";
	const sdk = src + "sdks/hop/index.ts";
	const clouds = "templates/spark-clouds/main.ts";
	const html = "templates/spark-clouds/view.html";
	const old = { revision: "old", files: new Map([[header, ""], [indexed, '#include "scene_input.h"'],
		[host, ""], [fixture, '#include "scene_input.h"'], ["package/scripts/perf/scene/bench.mjs", ""],
		[native + "child_ui.zig", ""], [native + "surfaces.zig", ""], [src + "ui-core/src/host/electrobun.zig", ""],
		[sdk, ""], [clouds, ""], [bindings, ""], [templates, 'read(dir, "main.ts")'], ["unrelated/main.ts", ""],
	]) };
	const tree = { revision: "new", files: new Map([...old.files,
		[host, '"$ZIG" c++ -std=c++17 indexed_test.cpp -o "$out"'],
		[fixture, '#include "scene_input.h"\n#ifdef THUNDER_SCENE_WAIT\n#endif'],
	]), inputPaths: new Set([html]) };
	assert.deepEqual(targets(analyze(old, old, [indexed]), "spark-host"), []);
	assert.deepEqual(targets(analyze(old, tree, [indexed]), "spark-host"), ["linux"]);
	const input = analyze(old, tree, [header]);
	assert.ok(input.testFiles.includes(indexed) && input.testFiles.includes(host));
	for (const file of [sdk, clouds, native + "child_ui.zig", native + "surfaces.zig", src + "ui-core/src/host/electrobun.zig"]) {
		const result = analyze(old, tree, [file]);
		assert.deepEqual(targets(result, "spark-scene"), ["linux", "win"], file);
		assert.equal(result.recommendations.find(s => s.suite === "spark-scene").revision, "new");
	}
	const sdkChange = analyze(old, tree, [sdk]);
	assert.ok(sdkChange.testFiles.includes(bindings) && sdkChange.testFiles.includes(templates));
	assert.deepEqual(targets(sdkChange, "spark-bindings"), ["linux"]);
	assert.ok(analyze(old, tree, [clouds]).testFiles.includes(templates));
	assert.ok(analyze(old, tree, [html]).testFiles.includes(templates));
	assert.ok(!analyze(old, tree, ["unrelated/main.ts"]).testFiles.includes(templates));
});

test("native RPC follows the instrumented revisions, named Zig SDK import, and bridge fragment", () => {
	const rpc = "package/scripts/perf/rpc/";
	const native = src + "hop/native/";
	const old = { revision: "old", files: new Map([
		[native + "views.zig", 'const loop = @import("loop.zig"); const sdk = @import("electrobun");'],
		[native + "loop.zig", ""], [src + "sdks/zig/electrobun.zig", ""],
	]) };
	const tree = { revision: "new", files: new Map([...old.files, [rpc + "bench.mjs", ""], [rpc + "benchmark.c", ""]]),
		inputPaths: new Set([rpc + "bridge.zig.part", ".github/workflows/performance.yml"]) };
	for (const file of [...tree.files.keys(), ...tree.inputPaths]) {
		const result = analyze(old, tree, [file]);
		assert.deepEqual(targets(result, "spark-rpc"), ["macos"], file);
		assert.equal(result.recommendations.find(r => r.suite === "spark-rpc").revision, "new");
		assert.equal(result.requiredCoverage, "full");
	}
});

test("Windows Zig release scheduling reaches the native comparison without promoting its scratch builds to release tests", () => {
	const scripts = "package/scripts/";
	const perf = scripts + "perf/windows/";
	const schedule = scripts + "windows-zig-projects.mjs";
	const contract = scripts + "windows-zig-projects.test.mjs";
	const driver = perf + "zig_build.py";
	const harness = perf + "zig-build.mjs";
	const measurement = perf + "test_zig_build.py";
	const workflow = ".github/workflows/performance.yml";
	const pins = ".github/actions/vendor-compiler/checksums.json";
	const build = "package/build.ts";
	const tree = { revision: "windows", files: new Map([
		[build, 'import "./scripts/windows-zig-projects.mjs"; await import("./scripts/perf/windows/zig-build.mjs")'],
		[schedule, ""], [contract, 'import "./windows-zig-projects.mjs"'],
		[driver, ""], [measurement, "import zig_build"], [harness, 'import "../../windows-zig-projects.mjs"'],
		[perf + "zig-build.test.mjs", 'import "./zig-build.mjs"; const input = "../../../build.ts";'],
		["scratch/build.ts", ""], [".github/actions/vendor-compiler/archive.mjs", ""],
		[src + "ui-core/src/lib.zig", 'const app = @import("ui.zig");'], [src + "ui-core/src/ui.zig", ""],
	]), inputPaths: new Set([workflow, pins]) };
	assert.deepEqual(targets(analyze(tree, tree, ["scratch/build.ts"]), "windows-zig"), []);
	for (const input of [workflow, build, driver, harness, measurement, schedule, pins, src + "ui-core/src/ui.zig"]) {
		const result = analyze(tree, tree, [input]);
		assert.deepEqual(targets(result, "windows-zig"), ["win"], input);
		assert.equal(result.requiredCoverage, "full");
	}
	const helper = analyze(tree, tree, [schedule]);
	assert.deepEqual(targets(helper, "test:windows-release-contract"), ["win"]);
	assert.ok(helper.testFiles.includes(contract));
	assert.deepEqual(targets(helper, "performance-contracts"), ["linux", "win"]);
	const probe = analyze(tree, tree, [driver]);
	assert.deepEqual(targets(probe, "performance-contracts"), ["win"]);
	assert.deepEqual(targets(probe, "test:windows-release-contract"), []);
	assert.ok(probe.testFiles.includes(measurement));
	const release = analyze(tree, tree, [contract]);
	assert.deepEqual(targets(release, "windows-zig"), []);
	assert.deepEqual(targets(release, "test:windows-release-contract"), ["win"]);
});

test("advisory limits discard partial results and preserve the compared revisions", () => {
	const core = src + "core/main.zig";
	const fixture = src + "shared/native-symbol-contract.test.ts";
	const base = { revision: "before", files: new Map([[core, ""], [fixture, ""]]) };
	const head = { revision: "after", files: new Map() };
	function limited(inputs, reason) {
		const r = analyze(base, head, inputs);
		assert.equal(r.requiredCoverage, "full");
		assert.deepEqual([r.base, r.head, r.changed], [base.revision, head.revision, inputs]);
		assert.ok(r.fallback.some(s => s.includes(reason)), r.fallback.join("\n"));
		assert.deepEqual(r.recommendations, []);
		assert.deepEqual(r.testFiles, []);
	}
	limited([core, ...Array.from({ length: 4096 }, (_, i) => "x" + i)], "4096");
	// Repeated same-name lookups must be bounded even if the edges coalesce.
	for (let i = 0; i < 320; i++) head.files.set(src + i + "/unit.ts", "");
	head.files.set(fixture, '"unit.ts" '.repeat(320));
	limited([core], "dependency edges");
	// A small cycle-rich graph can fit the graph budget but exceed the
	// separate traversal budget when many of its nodes are changed.
	head.files.clear();
	const names = Array.from({ length: 128 }, (_, i) => "module" + i + ".h");
	const body = names.map(name => '#include "' + name + '"').join("\n");
	for (const name of names) head.files.set(src + name, body);
	limited([core, ...head.files.keys()], "walk limit");
});

test("Windows wrapper freshness changes reach helper tests and the native UI runner", () => {
	const helper = "package/scripts/windows-ui-wrapper.mjs";
	const runner = "package/scripts/test-windows-ui-native.js";
	const checks = "package/scripts/windows-ui-wrapper.test.mjs";
	const linux = src + "native/linux/nativeWrapper.cpp";
	const win = src + "native/win/nativeWrapper.cpp";
	const header = src + "native/shared/webview_init.h";
	const windowsOnly = src + "native/win/webview2_navigation.h";
	const tree = trackedFiles(helper, runner, checks, linux, win, header, windowsOnly);
	const r = analyze(tree, tree, [helper]);
	assert.ok(r.testFiles.includes(runner) && r.testFiles.includes(checks));
	assert.deepEqual(targets(r, "windows-native-harness"), ["win"]);
	assert.deepEqual(targets(r, "test:unit"), ["linux", "macos", "win"]);
	assert.deepEqual(targets(analyze(tree, tree, [checks]), "test:windows-ui-native"), ["win"]);
	assert.ok(!analyze(tree, tree, [linux]).testFiles.includes(checks));
	const native = analyze(tree, tree, [header]);
	assert.ok(native.testFiles.includes(checks));
	assert.deepEqual(targets(native, "test:vm"), ["linux", "win"]);
	assert.deepEqual(targets(analyze(tree, tree, [windowsOnly]), "test:vm"), ["win"]);
});

test("the wrapper source plan reaches shipped artifacts, isolated fixtures and the Mac CoreText test", () => {
	const native = src + "native/";
	const shared = native + "shared/";
	const mac = native + "macos/";
	const runner = "package/scripts/test-wgpu-cube.mjs";
	const manifest = "package/scripts/native-wrapper-build.mjs";
	const text = src + "sdks/main/__tests__/native-text-bitmap.test.ts";
	const build = "package/build.ts";
	const workflow = ".github/workflows/release.yml";
	const all = ["linux", "macos", "win"];
	const roots = [native + "linux/nativeWrapper.cpp", mac + "nativeWrapper.mm", native + "win/nativeWrapper.cpp"];
	const tree = trackedFiles(manifest, shared + "wgpu_cube.cpp", shared + "wgpu_cube_test.cpp", shared + "wgpu_cube.h",
		mac + "ui_text.cpp", mac + "ui_text_test.cpp", text, src + "hop/native/wrapper.sh",
		"package/scripts/windows-ui-wrapper.mjs", "package/scripts/windows-ui-wrapper.test.mjs",
		"package/scripts/test-windows-browser-behavior.mjs", "package/scripts/test-macos-webview-resources.sh");
	for (const path of [...roots, build, workflow, "package/hutch.config.ts", src + "shared/build-dependencies.ts",
		native + "linux/tests/verify_cef_isolated.sh"]) tree.files.set(path, "");
	for (const [, path] of tree.files.get(manifest).matchAll(/"([\w./-]+\.(?:cpp|mm|cc))"/g)) {
		if (!tree.files.has(native + path)) tree.files.set(native + path, "");
	}
	const active = { revision: "release", files: new Map([...tree.files, [runner, ""],
		[workflow, "- name: Cube\n  run: node " + runner]]) };
	for (const input of [manifest, build, "package/hutch.config.ts", shared + "wgpu_cube.cpp", shared + "wgpu_cube.h"]) {
		const result = analyze(tree, active, [input]);
		assert.deepEqual(targets(result, "wgpu-cube"), all, input);
		assert.deepEqual(targets(result, "test:vm"), all, input);
		assert.deepEqual(targets(result, "test:windows-browser-behavior"), ["win"]);
		assert.deepEqual(targets(result, "test:windows-ui-native"), ["win"]);
		assert.deepEqual(targets(result, "cef-isolated"), ["linux"]);
		assert.ok(result.fallback.length && !result.fallback.some(f => f.startsWith("Unresolved")), input);
	}
	for (const input of [runner, workflow, src + "shared/build-dependencies.ts", shared + "wgpu_cube_test.cpp", ...roots]) {
		for (const [a, b] of [[tree, active], [active, tree]]) {
			const result = analyze(a, b, [input]);
			assert.deepEqual(targets(result, "wgpu-cube"), roots.includes(input) ? [all[roots.indexOf(input)]] : all, input);
			assert.equal(result.recommendations.find(r => r.suite === "wgpu-cube").revision, "release");
			assert.ok(result.testFiles.includes(runner));
		}
	}
	for (const input of [text, mac + "ui_text_test.cpp", mac + "ui_text.cpp"]) {
		const result = analyze(active, active, [input]);
		assert.deepEqual(targets(result, "macos-text"), input === text ? [] : ["macos"]);
		assert.deepEqual(targets(result, "test:vm"), ["macos"]);
		assert.ok(result.testFiles.includes(text));
		assert.deepEqual(targets(result, "spark-native-build"), input.endsWith("/ui_text.cpp") ? ["macos"] : []);
		assert.deepEqual(targets(result, "test:windows-ui-native"), []);
		assert.ok(result.fallback.length);
	}

	// A renamed translation unit can change platform. Preserve both consumers.
	const extra = native + "linux/extra.cpp";
	const header = shared + "extra.h";
	const move = (before, after) => ({ revision: after, files: new Map([...active.files, [header, ""],
		[extra, '#include "../shared/extra.h"'], [manifest, tree.files.get(manifest).replace(before, after)]]) });
	const linux = move('"linux/global_shortcuts.cpp"', '"linux/extra.cpp"');
	const win = move('"win/nativeWrapper.cpp"', '"win/nativeWrapper.cpp", "linux/extra.cpp"');
	assert.deepEqual(targets(analyze(linux, win, [header]), "test:vm"), ["linux", "win"]);
	const missing = { ...linux, files: new Map(linux.files) };
	missing.files.delete(extra);
	const removed = analyze(linux, missing, [header]);
	assert.deepEqual(targets(removed, "wgpu-cube"), all);
	assert.ok(removed.fallback.some(f => f.startsWith("Unresolved native wrapper")));
	const dynamic = move('"linux/global_shortcuts.cpp"', '...generated()');
	const uncertain = analyze(dynamic, dynamic, [header]);
	assert.deepEqual(targets(uncertain, "test:vm"), all);
	assert.ok(uncertain.fallback.some(f => f.startsWith("Unresolved native wrapper")));
	assert.equal(uncertain.requiredCoverage, "full");
});

test("cube fake exports reach only the Windows and Linux consumers while the fake itself reaches all fixtures", () => {
	const native = src + "native/";
	const shared = native + "shared/";
	const fake = shared + "wgpu_cube_fake.h";
	const exports = shared + "wgpu_cube_fake_exports.h";
	const tree = trackedFiles("package/scripts/test-windows-sessions.mjs", "package/scripts/test-macos-webview-resources.sh",
		native + "linux/tests/run_cef_parent_lifetime.sh");
	for (const [path, source] of [
		[fake, ""], [exports, '#include "wgpu_cube_fake.h"'],
		[shared + "windows_cube_test.cpp", '#include "wgpu_cube_fake_exports.h"'],
		[native + "linux/tests/wgpu_cube_fixture.cpp", '#include "../../shared/wgpu_cube_fake_exports.h"'],
		[native + "macos/webview_resources_cef.test.mm", '#include "../shared/wgpu_cube_fake.h"'],
		[shared + "wgpu_cube_test.cpp", '#include "wgpu_cube_fake.h"'], ["package/scripts/test-wgpu-cube.mjs", ""],
	]) tree.files.set(path, source);
	for (const input of [fake, exports]) {
		const result = analyze(tree, tree, [input]);
		assert.deepEqual(targets(result, "test:windows-sessions"), ["win"]);
		assert.deepEqual(targets(result, "linux-cef-parent"), ["linux"]);
		assert.deepEqual(targets(result, "macos-cef-resources"), input === fake ? ["macos"] : []);
		assert.deepEqual(targets(result, "wgpu-cube"), input === fake ? ["linux", "macos", "win"] : []);
		assert.deepEqual(targets(result, "test:vm"), []);
		assert.ok(result.fallback.length);
	}
});

test("version checks follow explicit metadata paths and the Rust helper in their own revision", () => {
	const config = "package/hutch.config.ts";
	const fixture = "package/scripts/version-config.test.mjs";
	const helper = "package/scripts/version-config.mjs";
	const tree = trackedFiles(config, fixture, helper);
	const manifests = ["package/package.json", "package/package-lock.json", "npm/electrobun/package.json"];
	const cargo = [src + "sdks/rust/Cargo.toml", src + "sdks/rust/Cargo.lock", "kitchen/Cargo.lock",
		"templates/rust-bvh/Cargo.lock", "templates/rust-flock-wgpu/Cargo.lock"];
	const other = "other/package.json";
	tree.inputPaths = new Set([...tree.files.keys(), ...manifests, ...cargo, other]);
	const suite = "test:version-bump";
	for (const input of [...manifests, ...cargo]) {
		const r = analyze(tree, tree, [input]);
		assert.deepEqual(targets(r, suite), ["linux", "macos", "win"], input);
		assert.deepEqual(r.recommendations.find(x => x.suite === suite).chain,
			cargo.includes(input) ? [input, helper, fixture] : [input, fixture]);
		assert.equal(r.advisoryOnly, true);
		assert.equal(r.requiredCoverage, "full");
		assert.ok(r.fallback.length);
	}
	assert.deepEqual(targets(analyze(tree, tree, [other]), suite), []);
	const old = { ...tree, revision: "old", files: new Map(tree.files) };
	old.files.set(config, tree.files.get(config).replace("scripts/version-config.test.mjs", "scripts/unrelated.test.mjs"));
	assert.deepEqual(targets(analyze(old, old, [manifests[0]]), suite), []);
	const removed = analyze(tree, old, [manifests[0]]);
	assert.equal(removed.recommendations.find(r => r.suite === suite).revision, tree.revision);
});

test("the Windows Spark dispatch compiles the native Updates menu fixture and its header", () => {
	const header = src + "hop/native/managed_updates_windows.h";
	const fixture = src + "hop/native/managed_updates_windows_test.cpp";
	const driver = "scripts/test-spark-webview2.mjs";
	const tree = trackedFiles(header, fixture, driver);
	for (const input of [header, fixture]) {
		const result = analyze(tree, tree, [input]);
		assert.deepEqual(targets(result, "spark-host"), ["win"]);
		assert.deepEqual(result.recommendations.find(r => r.suite === "spark-host").chain,
			input === header ? [header, fixture, driver] : [fixture, driver]);
	}
	const previous = { revision: "old", files: new Map(tree.files) };
	previous.files.set(driver, tree.files.get(driver).replace(fixture, "unrelated.cpp"));
	assert.deepEqual(targets(analyze(previous, previous, [header]), "spark-host"), []);
});

test("Spark inventory tracks SDK reads before and after the Core preflight was split out", () => {
	const core = src + "browser/hop/test-core-surface.mjs";
	const surface = src + "browser/hop/test-surface.mjs";
	const zig = src + "sdks/zig/electrobun.zig";
	const runtime = ["sdks/main/index.ts", "sdks/main/core/Utils.ts", "browser/hop/package-lock.json",
		"browser/hop/package.json"].map(file => src + file);
	const current = trackedFiles(core, surface, "package/hutch.config.ts", "package/scripts/test-vm.ts", "package/scripts/check-release.ts");
	for (const input of [zig, ...runtime]) current.files.set(input, "");
	const old = { revision: "old", files: new Map(current.files) };
	old.files.delete(core);
	old.files.set(surface, "// Combined public surface inventory");
	for (const tree of [old, current]) {
		for (const input of [zig, ...runtime]) {
			const report = analyze(tree, tree, [input]);
			assert.deepEqual(targets(report, "spark-bindings"), ["linux"], input);
			const chain = report.recommendations.find(r => r.suite === "spark-bindings").chain;
			assert.deepEqual(chain, tree === current && input === zig ? [zig, core, surface] : [input, surface], input);
			assert.deepEqual(targets(report, "dev:test"), tree === current && input === zig ? ["linux", "macos", "win"] : [], input);
		}
	}
	const report = analyze(current, current, [core]);
	assert.deepEqual(targets(report, "test:vm"), ["linux", "macos", "win"]);
	assert.deepEqual(targets(report, "spark-bindings"), ["linux"]);
});

test("Bun unit roots select the primary VM for the overlay regression and imported Vite aliases", () => {
	const config = "package/hutch.config.ts";
	const vm = "package/scripts/test-vm.ts";
	const overlay = src + "shared/windows-window-shell.test.ts";
	const vite = src + "config/electrobun-vite.ts";
	const aliases = src + "shared/electrobun-vite.test.ts";
	const socket = src + "browser/hostSocketLimits.test.ts";
	const ffi = src + "sdks/main/proc/ffiCString.test.ts";
	const all = ["linux", "macos", "win"];
	const tree = trackedFiles(config, vm, overlay, aliases, vite, socket, ffi);
	const old = { revision: "removed", files: new Map(tree.files).set(config,
		tree.files.get(config).replace("src/shared src/browser/hostSocketLimits.test.ts", "src/shared/warren")) };
	for (const [input, chain] of [[overlay, [overlay]], [vite, [vite, aliases]], [socket, [socket]]]) {
		for (const [base, head] of [[old, tree], [tree, old]]) {
			const result = analyze(base, head, [input]);
			assert.deepEqual(targets(result, "test:vm"), all, input);
			const hit = result.recommendations.find(r => r.suite === "test:vm");
			assert.deepEqual(hit.chain, chain);
			assert.equal(hit.revision, tree.revision);
			assert.deepEqual(targets(result, "architecture-checks"), []);
			assert.equal(result.requiredCoverage, "full");
		}
		assert.deepEqual(targets(analyze(old, old, [input]), "test:vm"), []);
	}
	assert.deepEqual(targets(analyze(tree, tree, [ffi]), "architecture-checks"), all);
	const noSecondary = { revision: "primary-only", files: new Map(tree.files).set(vm,
		tree.files.get(vm).replace("scripts/run-bun-test.js", "scripts/other.js")) };
	assert.deepEqual(targets(analyze(noSecondary, noSecondary, [ffi]), "architecture-checks"), []);
	const off = { revision: "off", files: new Map(tree.files).set(vm,
		tree.files.get(vm).replace('args: ["test:unit"]', 'args: ["test:unit-native"] // args: ["test:unit"]')) };
	for (const file of [overlay, aliases, socket]) {
		const report = analyze(off, off, [file]);
		assert.deepEqual(targets(report, "test:unit"), all);
		assert.deepEqual(targets(report, "test:vm"), []);
	}
});

test("unit selection follows directory expansion and explicit Node commands without crediting filename guesses", () => {
	const config = "package/hutch.config.ts";
	const node = src + "shared/spell-check.test.js";
	const webkit = "package/scripts/webkit-bridge-auth.test.mjs";
	const msvc = "package/scripts/windows-msvc-environment.test.mjs";
	const tree = trackedFiles(config, "package/scripts/test-vm.ts", node, webkit, msvc);
	const all = ["linux", "macos", "win"];
	const nested = src + "shared/nested/example.spec.ts";
	const other = src + "shared-extra/example.test.ts";
	const unlisted = src + "shared/unlisted.test.mjs";
	const source = src + "native/linux/nativeWrapper.cpp";
	const sourceReader = src + "shared/reader.test.ts";
	const utility = src + "shared/helper.ts";
	const leaf = src + "shared/leaf.ts";
	tree.files.set(sourceReader, 'read("nativeWrapper.cpp")');
	tree.files.set(nested, 'import { test } from "bun:test"; import "../helper"');
	tree.files.set(utility, 'import "./leaf"');
	tree.files.set(leaf, "");
	tree.files.set(other, "");
	tree.files.set(unlisted, "import { test } from 'node:test'");
	tree.files.set(source, "");
	for (const file of [other, unlisted]) {
		const report = analyze(tree, tree, [file]);
		assert.deepEqual(targets(report, "test:unit"), []);
		assert.deepEqual(targets(report, "test:vm"), []);
	}
	assert.deepEqual(targets(analyze(tree, tree, [nested]), "test:vm"), all);
	const viaHelper = analyze(tree, tree, [leaf]);
	assert.deepEqual(viaHelper.recommendations.find(r => r.suite === "test:vm").chain, [leaf, utility, nested]);
	const viaName = analyze(tree, tree, [source]);
	assert.ok(viaName.testFiles.includes(sourceReader));
	assert.deepEqual(targets(viaName, "test:vm"), ["linux"]);
	const withoutTail = { revision: "bun-only", files: new Map(tree.files).set(config,
		tree.files.get(config).replace(" && ${nativeUnitFixtureCommands}", "")) };
	for (const file of [node, webkit, msvc]) {
		assert.deepEqual(targets(analyze(tree, tree, [file]), "test:vm"), all, file);
		assert.deepEqual(targets(analyze(withoutTail, withoutTail, [file]), "test:vm"), [], file);
	}
});

test("whole-file platform guards constrain unit VMs while portable assertions still run everywhere", () => {
	const cases = [
		["shared/linux-global-shortcuts.test.ts", ["linux"]],
		["shared/windows-power.test.ts", ["win"]],
		["sdks/main/core/UtilsLinuxPaths.test.ts", ["linux"]],
		["sdks/main/__tests__/ffi-contract.test.ts", ["linux", "macos"]],
		["sdks/main/__tests__/native-text-bitmap.test.ts", ["macos"]],
		["shared/linux-native-file-dialog.test.ts", ["linux", "macos", "win"]],
		["config/stage-sidecars.test.ts", ["linux", "macos", "win"]],
	];
	const tree = trackedFiles("package/hutch.config.ts", "package/scripts/test-vm.ts", ...cases.map(([f]) => src + f));
	for (const [file, hosts] of cases) {
		const report = analyze(tree, tree, [src + file]);
		for (const suite of ["test:unit", "test:vm"]) assert.deepEqual(targets(report, suite), hosts, file);
	}
});

test("managed checks follow their own chained Bun command independently from the full VM and updater lists", () => {
	const config = "package/hutch.config.ts";
	const core = src + "sdks/main/core/";
	const pairs = [
		[src + "shared/naming.ts", src + "shared/naming.test.ts"],
		[core + "InstallationConfig.ts", core + "InstallationConfig.test.ts"],
		[core + "InsightsConfig.ts", core + "InsightsConfig.test.ts"],
		[core + "UpdaterClient.ts", core + "UpdaterFacade.test.ts"],
	];
	const exportsTest = src + "shared/devkit-sdk-exports.test.ts";
	const updaterOnly = core + "UtilsInstalledRoot.test.ts";
	const all = ["linux", "macos", "win"];
	const tree = trackedFiles(config, "package/scripts/test-vm.ts", ...pairs.flat(), exportsTest, updaterOnly);
	const removed = { revision: "removed", files: new Map(tree.files).set(config,
		tree.files.get(config).replace(/("test:managed-services":\s*"[^"]*?)node scripts\/run-bun-test\.js/, "$1echo")) };
	for (const input of [...pairs.flat(), exportsTest]) {
		assert.deepEqual(targets(analyze(removed, removed, [input]), "test:managed-services"), [], input);
		for (const [base, head] of [[removed, tree], [tree, removed]]) {
			const report = analyze(base, head, [input]);
			assert.deepEqual(targets(report, "test:managed-services"), all, input);
			const hit = report.recommendations.find(r => r.suite === "test:managed-services");
			assert.equal(hit.revision, tree.revision);
			assert.deepEqual(hit.chain, pairs.find(([source]) => source === input) ?? [input]);
			assert.equal(report.requiredCoverage, "full");
		}
	}
	const report = analyze(tree, tree, [updaterOnly]);
	assert.deepEqual(targets(report, "test:vm"), all);
	assert.deepEqual(targets(report, "test:managed-services"), []);
});

test("managed devkit exports resolve focused entries against the manifest of each revision", () => {
	const manifest = "package/package.json";
	const fixture = src + "shared/devkit-sdk-exports.test.ts";
	const tray = src + "sdks/main/entries/tray.ts";
	const other = src + "sdks/main/entries/insights.ts";
	const tree = trackedFiles("package/hutch.config.ts", "package/scripts/test-vm.ts", manifest, fixture, tray, other);
	const metadata = JSON.parse(tree.files.get(manifest));
	metadata.exports["./main/tray"] = metadata.exports["./main/insights"];
	const moved = { revision: "moved", files: new Map(tree.files).set(manifest, JSON.stringify(metadata)) };
	for (const [current, active, unused] of [[tree, tray, other], [moved, other, tray]]) {
		assert.deepEqual(targets(analyze(current, current, [unused]), "test:managed-services"), []);
		for (const input of [manifest, active]) {
			const report = analyze(current, current, [input]);
			assert.deepEqual(report.recommendations.find(r => r.suite === "test:managed-services").chain, [input, fixture]);
			if (input === manifest) {
				assert.deepEqual(report.recommendations.find(r => r.suite === "test:vm").chain, [manifest, fixture]);
				assert.ok(report.fallback.some(reason => reason.includes(manifest)));
			}
		}
	}
});

test("the shared WebView mock reaches every subprocess and the live desktop preflight", () => {
	const root = src + "sdks/main/";
	const shared = root + "__tests__/webviewLifecycle.fixture.ts";
	const cases = [["desktop", "core/desktop"], ["policy", "core/WebviewPolicy"], ["uiLifecycle", "__tests__/uiLifecycle"]];
	const tests = cases.map(([, name]) => root + name + ".test.ts");
	const config = "package/hutch.config.ts";
	const tree = trackedFiles(config, "package/scripts/test-vm.ts", shared, ...tests,
		...cases.map(([name]) => root + "__tests__/" + name + ".fixture.ts"));
	const report = analyze(tree, tree, [shared]);
	for (const test of tests) assert.ok(report.testFiles.includes(test), test);
	for (const suite of ["test:desktop-contracts", "test:unit", "test:vm"]) {
		assert.deepEqual(targets(report, suite), ["linux", "macos", "win"]);
	}
	const removed = { revision: "absent", files: new Map(tree.files) };
	removed.files.delete(config);
	assert.deepEqual(targets(analyze(removed, removed, [shared]), "test:desktop-contracts"), []);
});

test("macOS launch delivery follows the actual staged launcher, Core and wrapper", () => {
	const workflow = ".github/workflows/release.yml";
	const runner = "package/scripts/test-macos-launch-events.sh";
	const tree = trackedFiles(workflow, runner);
	const inputs = ["launcher/main.zig", "core/launch.zig", "core/main.zig", "native/macos/nativeWrapper.mm",
		"native/macos/launch_events.test.mm"].map(name => src + name);
	for (const input of inputs) tree.files.set(input, "");
	const old = { revision: "manual", files: new Map(tree.files) };
	old.files.delete(workflow);
	for (const input of [workflow, runner, ...inputs]) {
		assert.deepEqual(targets(analyze(old, old, [input]), "macos-launch-events"), [], input);
		const report = analyze(old, tree, [input]);
		assert.deepEqual(targets(report, "macos-launch-events"), ["macos"], input);
		const check = report.recommendations.find(r => r.suite === "macos-launch-events");
		assert.equal(check.revision, tree.revision);
		assert.equal(check.chain.at(-1), runner);
	}
});
