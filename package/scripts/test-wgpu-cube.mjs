// Exercise the exact host objects that shipped in the native wrapper. The
// fixture supplies Dawn entry points, so this needs no device or display.
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { selectHutchBinary } from "./hutch-launcher.mjs";
import { linuxWrapper, macosWrapper, windowsWrapper } from "./native-wrapper-build.mjs";
import { assertWindowsBinaryArchitecture } from "./windows-binary-architecture.mjs";
import { msvcEnvironment } from "./windows-msvc-environment.mjs";

const root = fileURLToPath(new URL("../", import.meta.url));
const [platform, wrapper] = {
	darwin: ["macos", macosWrapper],
	linux: ["linux", linuxWrapper],
	win32: ["win", windowsWrapper],
}[process.platform];
const win = platform === "win";
const include = join(root, "vendors", "wgpu", platform + "-" + process.arch, "include");
const directory = mkdtempSync(join(tmpdir(), "electrobun-wgpu-"));
try {
	const env = win ? msvcEnvironment({ arch: process.arch, env: process.env }) : process.env;
	const options = { cwd: directory, env, stdio: "inherit", timeout: 120_000, windowsHide: true };
	const object = name => join(root, wrapper.units.find(unit => unit.file === "shared/" + name + ".cpp").object);
	const request = object("wgpu_request");
	function compile(name, objects, library = false) {
		const source = join(root, "src/native/shared", name + ".cpp");
		const extension = library ? { win: ".dll", macos: ".dylib", linux: ".so" }[platform] : (win ? ".exe" : "");
		const executable = join(directory, name + extension);
		if (win) {
			execFileSync("cl.exe", ["/nologo", "/std:c++20", "/EHsc", "/MT", "/utf-8", "/DNOMINMAX",
				"/UNDEBUG", "/I" + include, ...(library ? ["/LD"] : []), source, ...objects, "/Fe" + executable], options);
			assertWindowsBinaryArchitecture(executable, process.arch);
		} else {
			const flags = library ? ["-fPIC", platform === "macos" ? "-dynamiclib" : "-shared"] : [];
			execFileSync(platform === "macos" ? "clang++" : "g++",
				["-std=c++20", "-pthread", "-UNDEBUG", "-I" + include, ...flags, source, ...objects, "-o", executable], options);
		}
		return executable;
	}
	const status = object("wgpu_status");
	for (const [name, objects] of [
		["wgpu_request", [request]],
		["wgpu_cube", [object("wgpu_cube"), request]],
		["wgpu_readback", [object("wgpu_readback"), request]],
		["wgpu_status", [status]],
	]) {
		const executable = compile(name + "_test", objects);
		execFileSync(executable, [], { ...options, timeout: 30_000 });
	}
	const library = compile("wgpu_status_ffi", [status], true);
	const fixture = join(root, "src/sdks/main/__tests__/webgpuStatus.ffi.ts");
	execFileSync(selectHutchBinary(), [fixture, library], { ...options, cwd: root, timeout: 45_000 });
} finally {
	rmSync(directory, { recursive: true, force: true });
}
