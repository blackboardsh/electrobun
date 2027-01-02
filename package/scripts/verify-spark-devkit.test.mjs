import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { copyFileSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { stageZigSdk } from "./stage-zig-sdk.mjs";
import { systemTarBinary } from "./windows-tar.mjs";
import { aotTools, verifySparkArchive, verifySparkExports, verifySparkFiles } from "./verify-spark-devkit.mjs";

const supervisor = { win: "ElectrobunSidecars.dll", linux: "libElectrobunSidecars.so", macos: "libElectrobunSidecars.dylib" };
function manifest(os) {
	const runtime = { coreLibrary: "core", nativeWrapper: "wrapper", nativeWrapperCef: os === "linux" ? "cef-wrapper" : "wrapper" };
	return { target: { os, arch: "arm64" }, layout: { runtime, sdks: { zig: { root: "zig-sdk" } } } };
}

for (const os of ["linux", "macos", "win"]) test(os + " release includes the projected SDK, AOT compiler and all Spark runners", t => {
	const dir = mkdtempSync(join(tmpdir(), "spark release "));
	t.after(() => rmSync(dir, { recursive: true, force: true }));
	const sdk = join(dir, "zig-sdk");
	stageZigSdk(fileURLToPath(new URL("../src", import.meta.url)), sdk);
	const release = manifest(os);
	const suffix = os === "win" ? ".exe" : "";
	const host = fileURLToPath(new URL("../src/hop/native/", import.meta.url));
	const runners = ["hop", "hop-ui", "hop-fast", "hop-ui-fast", "spark-worker", "spark-compact", "spark-compact-fast"].map(name => name + suffix);
	runners.push(supervisor[os]);
	mkdirSync(join(dir, "spark-aot"));
	for (const name of aotTools) copyFileSync(join(host, "aot", name), join(dir, "spark-aot", name));
	for (const name of ["spark-bundle.mjs", "spark-treeshake.mjs"]) copyFileSync(join(host, name), join(dir, name));
	for (const name of [...runners, "hop-compiler.mjs", "core", "wrapper", "cef-wrapper"]) {
		writeFileSync(join(dir, name), name);
	}
	const required = verifySparkFiles(dir, release);
	assert.ok(required.has("spark-treeshake.mjs"));
	const archive = join(dir, "release.tar.gz");
	const contents = [...required].filter(name => !name.startsWith("zig-sdk/"));
	const pack = entries => execFileSync(systemTarBinary(), ["-czf", archive, "--", ...entries], { cwd: dir });
	pack(["zig-sdk", ...contents]);
	verifySparkArchive(archive, required);
	for (const name of ["window_state.zig", "sidecar_rpc.zig", "ui/root.zig", "ui/render/ui.wgsl", "spark-native/component_vm.zig", "spark-native/component_presenter.zig", "spark-native/component_device.zig"]) {
		assert.ok(required.has("zig-sdk/" + name));
	}
	// The bundled CLI imports the selector even if tree shaking is disabled.
	pack(["zig-sdk", ...contents.filter(file => file !== "spark-treeshake.mjs")]);
	assert.throws(() => verifySparkArchive(archive, required), /Missing.*spark-treeshake\.mjs/);
	pack(contents);
	assert.throws(() => verifySparkArchive(archive, required), /Missing.*zig-sdk/);
	writeFileSync(join(dir, "spark-treeshake.mjs"), "stale");
	assert.throws(() => verifySparkFiles(dir, release), /Stale.*spark-treeshake\.mjs/);
	copyFileSync(join(host, "spark-treeshake.mjs"), join(dir, "spark-treeshake.mjs"));
	writeFileSync(join(sdk, "spark-native/component_vm.zig"), "stale");
	assert.throws(() => verifySparkFiles(dir, release), /Stale.*component_vm.zig/);
	stageZigSdk(fileURLToPath(new URL("../src", import.meta.url)), sdk);
	for (const name of runners) {
		assert.ok(required.has(name));
		rmSync(join(dir, name));
		assert.throws(() => verifySparkFiles(dir, release), error => error.message.includes(name));
		writeFileSync(join(dir, name), name);
	}
	for (const name of aotTools) {
		assert.ok(required.has("spark-aot/" + name));
		writeFileSync(join(dir, "spark-aot", name), "stale");
		assert.throws(() => verifySparkFiles(dir, release), /Stale.*spark-aot/);
		copyFileSync(join(host, "aot", name), join(dir, "spark-aot", name));
	}
});

for (const os of ["linux", "macos", "win"]) test(os + " verifies exports from each release library", () => {
	const operations = "electrobunSidecarStart electrobunSidecarRead electrobunSidecarWrite electrobunSidecarReady electrobunSidecarCloseInput electrobunSidecarWait electrobunSidecarCancel electrobunSidecarRelease electrobunSidecarShutdown";
	const records = {
		core: "electrobun_core_run_main_thread setWebviewHostTransportEnabled createWindow createWGPUView setWGPUViewFrame getWindowContentSize resizeWebview webviewFocus webviewSetHidden webviewSetPassthrough " + operations,
		[supervisor[os]]: operations,
		wrapper: "initWGPUView initWebview uiRunOnMainThread wgpuViewSetUIDestroyHandler wgpuViewSetUIHandlers wgpuViewSetUIMotionHandler wgpuViewRequestFrame wgpuViewRequestFrameAfter wgpuViewSetImeRect wgpuViewGetMetrics wgpuViewGetNativeHandle wgpuViewBeginWindowDrag uiSetCursor",
	};
	if (os === "macos") records.wrapper += " setWGPUKeyHandler setWGPUPointerHandler resizeWebview setNextWebviewFlags";
	if (os === "linux") {
		records.wrapper += " wgpuViewGetNativeDisplay";
		records["cef-wrapper"] = records.wrapper;
	}
	const calls = [];
	const verify = (omitted, kit = manifest(os)) => verifySparkExports(".", kit, (tool, args) => {
		const file = args.at(-1);
		calls.push(file);
		return records[file].split(" ").filter(name => file + "/" + name !== omitted).map(name => {
			if (os === "win") return "           62   3D 000058C0 " + name;
			if (os === "linux") return name + "@@V1 T 100 10";
			return "_" + name;
		}).join("\r\n");
	}, () => ({}));
	verify();
	assert.deepEqual(calls, Object.keys(records));
	if (os !== "win") {
		const kit = { ...manifest(os), sidecarOwnerVersion: 1 };
		const owner = ["Prepare", "Run", "Stop"].map(op => "electrobunSidecarOwner" + op + "V1");
		assert.throws(() => verify(null, kit), /missing.*electrobunSidecarOwnerPrepareV1/);
		records[supervisor[os]] += " " + owner.join(" ");
		verify(null, kit);
		for (const name of owner) assert.throws(() => verify(supervisor[os] + "/" + name, kit), new RegExp(name));
	}
	for (const file of ["core", supervisor[os]]) {
		assert.throws(() => verify(file + "/electrobunSidecarReady"), /missing.*electrobunSidecarReady/);
	}
	assert.throws(() => verify("core/webviewFocus"), /core missing.*webviewFocus/);
	assert.throws(() => verify("wrapper/wgpuViewSetUIHandlers"), /wrapper missing.*wgpuViewSetUIHandlers/);
	assert.throws(() => verify("wrapper/wgpuViewSetUIMotionHandler"), /wrapper missing.*wgpuViewSetUIMotionHandler/);
	if (os === "linux") assert.throws(() => verify("cef-wrapper/wgpuViewSetUIMotionHandler"), /cef-wrapper missing.*wgpuViewSetUIMotionHandler/);
	assert.throws(() => verify("wrapper/wgpuViewRequestFrameAfter"), /wrapper missing.*wgpuViewRequestFrameAfter/);
	if (os === "linux") assert.throws(() => verify("cef-wrapper/wgpuViewRequestFrameAfter"), /cef-wrapper missing.*wgpuViewRequestFrameAfter/);
	if (os === "linux") assert.throws(() => verify("cef-wrapper/wgpuViewGetNativeDisplay"), /cef-wrapper missing/);
	if (os === "macos") assert.throws(() => verify("wrapper/setNextWebviewFlags"), /setNextWebviewFlags/);
});
