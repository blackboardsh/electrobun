// Exercise the exact host object that shipped in the native wrapper. The
// fixture supplies Dawn entry points, so this needs no device or display.
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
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
	const source = join(root, "src/native/shared/wgpu_cube_test.cpp");
	const object = join(root, wrapper.units.find(unit => unit.file === "shared/wgpu_cube.cpp").object);
	const executable = join(directory, win ? "cube.exe" : "cube");
	if (win) {
		execFileSync("cl.exe", ["/nologo", "/std:c++20", "/EHsc", "/MT", "/utf-8", "/DNOMINMAX",
			"/UNDEBUG", "/I" + include, source, object, "/Fe" + executable], options);
		assertWindowsBinaryArchitecture(executable, process.arch);
	} else {
		execFileSync(platform === "macos" ? "clang++" : "g++",
			["-std=c++20", "-pthread", "-UNDEBUG", "-I" + include, source, object, "-o", executable], options);
	}
	execFileSync(executable, [], { ...options, timeout: 30_000 });
} finally {
	rmSync(directory, { recursive: true, force: true });
}
