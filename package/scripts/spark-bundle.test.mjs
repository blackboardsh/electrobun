import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { bundleSpark } from "../src/hop/native/spark-bundle.mjs";
import { fullRuntimeReason } from "../src/hop/native/spark-treeshake.mjs";

const wasm = Buffer.from("0061736d01000000", "hex");
const scene = '<gpuview id="scene"></gpuview>';

// Valid WASM with a memory, a start function and a frame callback. Keep
// sections shorter than 128 bytes so their lengths fit in one LEB128 byte.
function sceneWasm(calls = ["hop.submit"], start = "start", frame = "frame") {
	const name = s => [s.length, ...Buffer.from(s)];
	const section = (id, data) => [id, data.length, ...data];
	const imports = calls.flatMap(key => {
		const [module, field] = key.split(".");
		return [...name(module), ...name(field), 0, field === "indexed" ? 3 : 2];
	});
	return Buffer.from([
		...wasm,
		...section(1, [4,
			0x60, 0, 0, // start()
			0x60, 5, 0x7d, 0x7d, 0x7d, 0x7d, 0x7f, 0, // frame(f32, f32, f32, f32, i32)
			0x60, 2, 0x7f, 0x7f, 0, // submit(i32, i32)
			0x60, 3, 0x7f, 0x7f, 0x7f, 0, // indexed(i32, i32, i32)
		]),
		...section(2, [calls.length, ...imports]),
		...section(3, [2, 0, 1]),
		...section(5, [1, 0, 1]),
		...section(7, [3, ...name("memory"), 2, 0, ...name(start), 0, calls.length, ...name(frame), 0, calls.length + 1]),
		...section(10, [2, 2, 0, 0x0b, 2, 0, 0x0b]), // Both exported functions are empty.
	]);
}

function input(t, os, arch, guest = wasm) {
	const devkit = mkdtempSync(join(tmpdir(), "spark kit "));
	t.after(() => rmSync(devkit, { recursive: true, force: true }));
	const resources = join(devkit, "resources");
	mkdirSync(join(resources, "app/views"), { recursive: true });
	writeFileSync(join(resources, "main.wasm"), guest);
	writeFileSync(join(resources, "app/views/page.wasm"), wasm);
	writeFileSync(join(devkit, "native-devkit.json"), JSON.stringify({
		product: { name: "electrobun", version: "2.0.0" }, target: { os, arch },
	}));
	const exe = os === "win" ? ".exe" : "";
	const ext = os === "win" ? ".dll" : os === "linux" ? ".so" : ".dylib";
	const files = ["hop", "hop-ui", "hop-fast", "hop-ui-fast", "spark-compact", "spark-compact-fast",
		"launcher", "bspatch", "zig-zstd"].map(f => f + exe);
	files.push("libNativeWrapper" + ext, (exe ? "" : "lib") + "ElectrobunCore" + ext, "libasar" + ext);
	if (exe) files.push("WebView2Loader.dll", "d3dcompiler_47.dll");
	for (const file of files) writeFileSync(join(devkit, file), file);
	mkdirSync(join(devkit, "spark-aot"));
	// Only the release matrix compiles machine code. Record the requested
	// target in place of the guest for this offline packaging check.
	writeFileSync(join(devkit, "spark-aot/compile.mjs"), `
		import { readFileSync, writeFileSync } from "node:fs";
		import assert from "node:assert/strict";
		const value = flag => process.argv[process.argv.indexOf(flag) + 1];
		assert.equal(readFileSync(value("--wasm")).toString("hex"), "${guest.toString("hex")}");
		writeFileSync(value("--out"), value("--target"));
	`);
	const options = { devkit, resources, name: "Hello Spark", version: "1.0.0", identifier: "test.spark" };
	return { options, exe, ext };
}

for (const os of ["linux", "macos", "win"]) for (const arch of ["arm64", "x64"]) {
	test(os + "-" + arch + " bundles only the selected Spark guest", t => {
		const { options, exe, ext } = input(t, os, arch);
		for (const thunder of [false, true]) for (const optimize of [undefined, "releaseFast"]) {
			const fast = optimize === "releaseFast";
			const output = join(options.devkit, String(thunder) + optimize);
			const folder = bundleSpark({ ...options, output, thunder, optimize });
			const root = os === "macos" ? join(folder, "Contents") : folder;
			const bin = join(root, os === "macos" ? "MacOS" : "bin");
			const build = JSON.parse(readFileSync(join(root, "Resources/build.json"), "utf8"));
			assert.equal(build.buildEnvironment, "dev");
			assert.ok(existsSync(join(bin, "bspatch" + exe)));
			assert.ok(existsSync(join(bin, "zig-zstd" + exe)));
			assert.equal(build.managedUpdateControls, undefined);
			const guest = join(bin, "spark-guest" + ext);
			assert.equal(readFileSync(join(bin, "spark" + exe), "utf8"), (thunder ? "hop" : "hop-ui") + (fast ? "-fast" : "") + exe);
			assert.equal(existsSync(guest), fast);
			assert.equal(existsSync(join(root, "Resources/main.wasm")), !fast);
			assert.deepEqual(readFileSync(join(root, "Resources/app/views/page.wasm")), wasm);
			if (fast) assert.equal(readFileSync(guest, "utf8"), (os === "win" ? "windows" : os) + "-" + arch);
		}
	});
	test(os + "-" + arch + " bundles only the compact host and selected scene engine", t => {
		const { options, exe, ext } = input(t, os, arch, sceneWasm());
		writeFileSync(join(options.resources, "view.html"), scene);
		for (const optimize of ["releaseSmall", "releaseFast"]) {
			const fast = optimize === "releaseFast";
			const output = join(options.devkit, optimize);
			const folder = bundleSpark({ ...options, output, treeshake: true, optimize });
			const root = os === "macos" ? join(folder, "Contents") : folder;
			const bin = join(root, os === "macos" ? "MacOS" : "bin");
			const build = JSON.parse(readFileSync(join(root, "Resources/build.json"), "utf8"));
			assert.equal(build.sparkProfile, "scene");
			const files = ["launcher" + exe, "spark" + exe];
			if (fast) files.push("spark-guest" + ext);
			assert.deepEqual(readdirSync(bin).sort(), files.sort());
			assert.equal(readFileSync(join(bin, "spark" + exe), "utf8"), "spark-compact" + (fast ? "-fast" : "") + exe);
			assert.equal(existsSync(join(root, "Resources/main.wasm")), !fast);
			assert.deepEqual(readFileSync(join(root, "Resources/app/views/page.wasm")), wasm);
		}
	});
}

test("scene selector allowlist matches the native handler table", () => {
	// A stale allowlist can package a guest that its chosen host cannot run.
	const host = readFileSync(new URL("../src/hop/native/compact/host.cpp", import.meta.url), "utf8");
	const selector = readFileSync(new URL("../src/hop/native/spark-treeshake.mjs", import.meta.url), "utf8");
	const bindings = Array.from(host.matchAll(/\bX\(\s*(\w+)\s*,\s*(\w+)\s*,\s*\w+\s*\)/g), m => m[1] + "." + m[2]);
	const allowlist = selector.match(/sceneImports\s*=\s*new Set\(\[([^\]]*)\]/);
	assert.ok(bindings.includes("hop.submit") && allowlist);
	assert.deepEqual(Array.from(allowlist[1].matchAll(/["']([\w.]+)["']/g), m => m[1]).sort(), bindings.sort());
});

test("scene selection requires Thunder draws, supported imports, callbacks and a bare full-window view", t => {
	const { options: { resources } } = input(t, "linux", "x64");
	const reason = (...args) => fullRuntimeReason(new WebAssembly.Module(sceneWasm(...args)), resources);
	assert.match(reason(), /view/);
	writeFileSync(join(resources, "view.html"), "<gpuview/>");
	assert.equal(reason(), null);
	assert.equal(reason(["hop.indexed"]), null);
	assert.match(reason(["hop.move"]), /no Thunder scene/);
	assert.match(reason(["hop.submit", "hop.submit"]), /unsupported import/);
	assert.match(reason(["hop.submit", "other.submit"]), /unsupported import/);
	assert.match(reason(undefined, "init"), /missing start/);
	assert.match(reason(undefined, "start", "paint"), /missing frame/);
	writeFileSync(join(resources, "style.css"), `
		body { margin: 0; background: transparent; }
		gpuview { display: block; width: 100vw; height: 100vh; }
	`);
	assert.equal(reason(["hop.submit", "hop.indexed"]), null);
	for (const view of ['<gpuview src="custom"/>', scene + scene, '<gpuview>text</gpuview>']) {
		writeFileSync(join(resources, "view.html"), view);
		assert.match(reason(), /view/);
	}
	writeFileSync(join(resources, "view.html"), scene);
	writeFileSync(join(resources, "style.css"), " ".repeat(16385));
	assert.match(reason(), /styles/);
});

for (const [label, change] of [
	["opt-in omitted", { config: { treeshake: undefined } }],
	["disabled", { config: { treeshake: false } }],
	["Thunder disabled", { config: { thunder: false } }],
	["managed updates", { config: { managedUpdateControls: true } }],
	["analytics", { config: { insightsEnabled: true } }],
	["missing compact host", { missing: "spark-compact" }],
	["missing compact AOT host", { missing: "spark-compact-fast", config: { optimize: "releaseFast" } }],
	["unsupported import", { guest: sceneWasm(["hop.submit", "hop.webview"]) }],
	["extra markup", { view: scene + "<button>Pause</button>" }],
	["custom CSS", { css: "gpuview { width: 50vw; height: 100vh; }" }],
]) {
	test("scene uses full host with " + label, t => {
		const { options } = input(t, "linux", "arm64", change.guest ?? sceneWasm());
		writeFileSync(join(options.resources, "view.html"), change.view ?? scene);
		if (change.css) writeFileSync(join(options.resources, "style.css"), change.css);
		if (change.missing) rmSync(join(options.devkit, change.missing));
		const output = join(options.devkit, "out");
		const folder = bundleSpark({ ...options, output, treeshake: true, ...change.config });
		const build = JSON.parse(readFileSync(join(folder, "Resources/build.json"), "utf8"));
		assert.equal(build.sparkProfile, undefined);
		const fast = change.config?.optimize === "releaseFast";
		const host = change.config?.thunder === false ? "hop-ui" : "hop";
		assert.equal(readFileSync(join(folder, "bin/spark"), "utf8"), host + (fast ? "-fast" : ""));
		assert.ok(existsSync(join(folder, "bin/libNativeWrapper.so")));
		assert.equal(existsSync(join(folder, "bin/spark-guest.so")), fast);
		assert.equal(existsSync(join(folder, "Resources/main.wasm")), !fast);
	});
}

test("invalid modes and incomplete fast kits never silently ship an interpreter", t => {
	const { options } = input(t, "linux", "arm64");
	const build = optimize => bundleSpark({ ...options, output: join(options.devkit, "release"), optimize });
	assert.throws(() => build("fast"), /Invalid Spark optimization/);
	rmSync(join(options.devkit, "hop-fast"));
	assert.throws(() => build("releaseFast"), /Missing runtime file hop-fast/);
});

test("UI host keeps desktop services and only drops the unused Thunder renderer", t => {
	const { options } = input(t, "linux", "arm64", sceneWasm(["hop.move"], "start", "tick"));
	writeFileSync(join(options.resources, "view.html"), "<main><button>Click</button></main>");
	for (const optimize of ["releaseSmall", "releaseFast"]) {
		const output = join(options.devkit, optimize);
		const folder = bundleSpark({ ...options, output, optimize, treeshake: true, managedUpdateControls: true });
		assert.equal(readFileSync(join(folder, "bin/spark"), "utf8"), optimize === "releaseSmall" ? "hop-ui" : "hop-ui-fast");
		assert.ok(existsSync(join(folder, "bin/libElectrobunCore.so")));
		assert.equal(existsSync(join(folder, "bin/bspatch")), false);
		assert.equal(existsSync(join(folder, "bin/zig-zstd")), false);
		assert.equal(JSON.parse(readFileSync(join(folder, "Resources/build.json"), "utf8")).sparkProfile, "ui");
	}
});

test("UI selection stays conservative for mixed content and dynamic views", t => {
	for (const [name, calls, frame, view] of [
		["future API", ["hop.unrecognized"], "tick", "<main/>"],
		["extra window", ["hop.uiWindow"], "tick", "<main/>"],
		["ray queries", ["hop.rayCommand"], "tick", "<main/>"],
		["draws", ["hop.submit"], "tick", "<main/>"],
		["callback", ["hop.move"], "frame", "<main/>"],
		["scene", ["hop.move"], "tick", "<main><gpuview/></main>"],
		["unknown markup", ["hop.move"], "tick", " ".repeat(16385)],
		["old kit", ["hop.move"], "tick", "<main/>"],
	]) {
		const { options } = input(t, "linux", "x64", sceneWasm(calls, "start", frame));
		if (name === "old kit") rmSync(join(options.devkit, "hop-ui"));
		writeFileSync(join(options.resources, "view.html"), view);
		const folder = bundleSpark({ ...options, output: join(options.devkit, "out"), treeshake: true });
		assert.equal(readFileSync(join(folder, "bin/spark"), "utf8"), "hop", name);
	}
});

test("selector reached through a devkit symlink still analyzes the guest", t => {
	const { options } = input(t, "linux", "arm64");
	const source = fileURLToPath(new URL("../src/hop/native/", import.meta.url));
	const kit = join(options.devkit, "project-kit");
	symlinkSync(source, kit, "junction");
	const wasmPath = join(options.resources, "main.wasm");
	const select = () => spawnSync(process.execPath, [join(kit, "spark-treeshake.mjs"), wasmPath, options.resources]);
	assert.equal(select().status, 2);
	writeFileSync(wasmPath, sceneWasm(["hop.move"], "start", "tick"));
	assert.equal(select().status, 3);
	writeFileSync(wasmPath, sceneWasm());
	writeFileSync(join(options.resources, "view.html"), scene);
	assert.equal(select().status, 0);
	writeFileSync(wasmPath, "invalid");
	assert.equal(select().status, 1);
});
