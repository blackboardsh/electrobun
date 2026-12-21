import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { stageZigSdk } from "./stage-zig-sdk.mjs";
import { verifySparkArchive, verifySparkExports, verifySparkFiles } from "./verify-spark-devkit.mjs";

function manifest(os) {
	const runtime = { coreLibrary: "core", nativeWrapper: "wrapper", nativeWrapperCef: os === "linux" ? "cef-wrapper" : "wrapper" };
	return { target: { os, arch: "arm64" }, layout: { runtime, sdks: { zig: { root: "zig-sdk" } } } };
}

test("the release must include a current projected SDK and both Spark runners", t => {
	const dir = mkdtempSync(join(tmpdir(), "spark release "));
	t.after(() => rmSync(dir, { recursive: true, force: true }));
	const sdk = join(dir, "zig-sdk");
	stageZigSdk(fileURLToPath(new URL("../src", import.meta.url)), sdk);
	const release = manifest("linux");
	for (const name of ["hop", "hop-ui", "hop-compiler.mjs", "spark-bundle.mjs", "core", "wrapper", "cef-wrapper"]) {
		writeFileSync(join(dir, name), name);
	}
	const required = verifySparkFiles(dir, release);
	const archive = join(dir, "release.tar.gz");
	const contents = [...required].filter(name => !name.startsWith("zig-sdk/"));
	execFileSync("tar", ["-czf", archive, "zig-sdk", ...contents], { cwd: dir });
	verifySparkArchive(archive, required);
	for (const name of ["ui/root.zig", "ui/render/ui.wgsl", "spark-native/component_vm.zig", "spark-native/component_presenter.zig"]) {
		assert.ok(required.has("zig-sdk/" + name));
	}
	execFileSync("tar", ["-czf", archive, ...contents], { cwd: dir });
	assert.throws(() => verifySparkArchive(archive, required), /Missing.*zig-sdk/);
	writeFileSync(join(sdk, "spark-native/component_vm.zig"), "stale");
	assert.throws(() => verifySparkFiles(dir, release), /Stale.*component_vm.zig/);
	stageZigSdk(fileURLToPath(new URL("../src", import.meta.url)), sdk);
	rmSync(join(dir, "hop-ui"));
	assert.throws(() => verifySparkFiles(dir, release), /hop-ui/);
});

for (const os of ["linux", "macos", "win"]) test(os + " verifies exports from each release library", () => {
	const records = {
		core: "electrobun_core_run_main_thread setWebviewHostTransportEnabled createWindow createWGPUView setWGPUViewFrame getWindowContentSize resizeWebview webviewFocus webviewSetHidden webviewSetPassthrough",
		wrapper: "initWGPUView initWebview uiRunOnMainThread wgpuViewSetUIDestroyHandler wgpuViewSetUIHandlers wgpuViewRequestFrame wgpuViewSetImeRect wgpuViewGetMetrics wgpuViewGetNativeHandle wgpuViewBeginWindowDrag uiSetCursor",
	};
	if (os === "macos") records.wrapper += " setWGPUKeyHandler setWGPUPointerHandler resizeWebview setNextWebviewFlags";
	if (os === "linux") {
		records.wrapper += " wgpuViewGetNativeDisplay";
		records["cef-wrapper"] = records.wrapper;
	}
	const calls = [];
	const verify = omitted => verifySparkExports(".", manifest(os), (tool, args) => {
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
	assert.throws(() => verify("core/webviewFocus"), /core missing.*webviewFocus/);
	assert.throws(() => verify("wrapper/wgpuViewSetUIHandlers"), /wrapper missing.*wgpuViewSetUIHandlers/);
	if (os === "linux") assert.throws(() => verify("cef-wrapper/wgpuViewGetNativeDisplay"), /cef-wrapper missing/);
	if (os === "macos") assert.throws(() => verify("wrapper/setNextWebviewFlags"), /setNextWebviewFlags/);
});
