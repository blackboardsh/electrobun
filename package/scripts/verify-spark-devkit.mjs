import { execFileSync } from "node:child_process";
import { lstatSync, readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { componentFiles, zigSdkFiles } from "./stage-zig-sdk.mjs";
import { msvcEnvironment } from "./windows-msvc-environment.mjs";
import { systemTarBinary } from "./windows-tar.mjs";

// The Zig host opens the core and the GPU UI host resolves its own symbols
// from the native wrapper. Inspect both without loading either library.
const supervisor = { win: "ElectrobunSidecars.dll", linux: "libElectrobunSidecars.so", macos: "libElectrobunSidecars.dylib" };
const sidecarExports = ["Start", "Read", "Write", "Ready", "CloseInput", "Wait", "Cancel", "Release", "Shutdown"]
	.map(method => "electrobunSidecar" + method);
const core = [
	...sidecarExports,
	"electrobun_core_run_main_thread", "setWebviewHostTransportEnabled",
	"createWindow", "createWGPUView", "setWGPUViewFrame", "getWindowContentSize",
	"resizeWebview", "webviewFocus", "webviewSetHidden", "webviewSetPassthrough",
];
const wrapper = [
	"initWGPUView", "initWebview", "uiRunOnMainThread", "wgpuViewSetUIDestroyHandler",
	"wgpuViewSetUIHandlers", "wgpuViewSetUIMotionHandler",
	"wgpuViewRequestFrame", "wgpuViewRequestFrameAfter", "wgpuViewSetImeRect", "wgpuViewGetMetrics",
	"wgpuViewGetNativeHandle", "wgpuViewBeginWindowDrag", "uiSetCursor",
];
const extras = {
	macos: ["setWGPUKeyHandler", "setWGPUPointerHandler", "resizeWebview", "setNextWebviewFlags"],
	linux: ["wgpuViewGetNativeDisplay"],
	win: [],
};
const options = { encoding: "utf8", maxBuffer: 8 * 1024 * 1024, windowsHide: true };

export function verifySparkExports(root, { target: { os, arch }, layout: { runtime }, sidecarOwnerVersion },
	inspect = execFileSync, windowsEnvironment = msvcEnvironment) {
	const dll = os === "win" && { ...options, env: windowsEnvironment({ arch }) };
	function check(file, required) {
		const path = join(root, file);
		let symbols;
		if (os === "win") {
			const output = inspect("dumpbin.exe", ["/nologo", "/exports", path], dll);
			// Only named entries in the export table (ordinal, hint, RVA, name).
			symbols = new Set(Array.from(output.matchAll(/^[ \t]*\d+\s+[0-9A-F]+\s+[0-9A-F]+\s+(\w+)/gim), m => m[1]));
		} else if (os === "macos") {
			const cpu = arch === "arm64" ? arch : "x86_64";
			const output = inspect("/usr/bin/nm", ["-arch", cpu, "-gjU", path], options);
			symbols = new Set(output.split(/\s+/).map(name => name.replace(/^_/, "")));
		} else {
			const output = inspect("nm", ["-D", "--defined-only", "--format=posix", path], options);
			symbols = new Set(output.split("\n").map(row => row.split(/[ @]/, 1)[0]));
		}
		const missing = required.filter(name => !symbols.has(name));
		if (missing.length) throw Error(file + " missing Spark exports: " + missing.join(", "));
	}
	check(runtime.coreLibrary, core);
	check(supervisor[os], sidecarOwnerVersion === 1 ? [...sidecarExports,
		"electrobunSidecarOwnerPrepareV1", "electrobunSidecarOwnerRunV1", "electrobunSidecarOwnerStopV1"] : sidecarExports);
	for (const file of new Set([runtime.nativeWrapper, runtime.nativeWrapperCef])) {
		check(file, [...wrapper, ...extras[os]]);
	}
}

// Validate exactly what Hutch projects. Generic native-devkit schema checks
// deliberately allow older releases where Zig had only the top-level SDK.
export const aotTools = ["compile.mjs", "gen-bridge.mjs", "bridge.c"];

export function verifySparkFiles(root, manifest) {
	const { runtime, sdks: { zig } } = manifest.layout;
	const src = fileURLToPath(new URL("../src", import.meta.url));
	const suffix = manifest.target.os === "win" ? ".exe" : "";
	const entries = new Set([runtime.coreLibrary, runtime.nativeWrapper, runtime.nativeWrapperCef,
		supervisor[manifest.target.os], "spark-worker" + suffix, "spark-compact" + suffix, "spark-compact-fast" + suffix,
		"hop" + suffix, "hop-ui" + suffix, "hop-fast" + suffix, "hop-ui-fast" + suffix, "hop-compiler.mjs"]);
	function source(from, file) {
		if (!readFileSync(join(src, from)).equals(readFileSync(join(root, file)))) {
			throw Error("Stale Spark SDK file: " + file);
		}
		entries.add(file);
	}
	for (const name of ["spark-bundle.mjs", "spark-treeshake.mjs"]) source("hop/native/" + name, name);
	for (const name of aotTools) source("hop/native/aot/" + name, "spark-aot/" + name);
	for (const name of zigSdkFiles) source("sdks/zig/" + name, zig.root + "/" + name);
	for (const name of componentFiles) source("hop/native/" + name, zig.root + "/spark-native/" + name);
	for (const path of readdirSync(join(src, "ui-core/src"), { recursive: true })) {
		const name = path.replaceAll("\\", "/");
		if (lstatSync(join(src, "ui-core/src", name)).isFile()) source("ui-core/src/" + name, zig.root + "/ui/" + name);
	}
	for (const file of entries) {
		const stat = lstatSync(join(root, file));
		if (!stat.isFile() || !stat.size) throw Error("Invalid Spark devkit file: " + file);
	}
	return entries;
}

export function verifySparkArchive(archive, expected) {
	const paths = execFileSync(systemTarBinary(), ["-tzf", archive], options).split(/\r?\n/);
	const files = new Set(paths.map(path => path.replaceAll("\\", "/").replace(/^\.\//, "")));
	for (const file of expected) {
		if (!files.has(file)) throw Error("Missing from Spark devkit archive: " + file);
	}
}
