import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { appendFileSync, readFileSync } from "node:fs";
import { join, resolve, win32 } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { hasWrapperOverrides } from "../../../package/scripts/cef-wrapper-cache.mjs";
import {
	findVisualStudioInstallation, loadMsvcEnvironment, windowsEnvironmentValue as value,
} from "../../../package/scripts/windows-msvc-environment.mjs";

const repository = fileURLToPath(new URL("../../../", import.meta.url));
const probe = (cmd, ...args) => execFileSync(cmd, args, { encoding: "utf8" }).trim();

function windowsTools(env, run, { find = findVisualStudioInstallation, load = loadMsvcEnvironment } = {}) {
	// build.ts selects CMake before calling the latest VS installation's
	// vcvarsall. The developer shell supplied by Actions can be different.
	const selected = find("arm64", env);
	if (!selected) return;
	const cmake = run("where.exe", "cmake").split(/\r?\n/, 1)[0].trim();
	if (!cmake) return;
	const msvc = load(selected.vcvars, "arm64", env);
	const installation = value(msvc, "VSINSTALLDIR");
	if (hasWrapperOverrides("win", msvc) || value(msvc, "VSCMD_ARG_TGT_ARCH").toLowerCase() !== "arm64" ||
		!installation || win32.relative(selected.installation, installation) !== "") return;
	const fields = ["VSCMD_ARG_HOST_ARCH", "VCToolsVersion", "VCToolsInstallDir",
		"WindowsSDKVersion", "WindowsSdkDir", "UCRTVersion", "UniversalCRTSdkDir"];
	return [cmake, run(cmake, "--version"), value(env, "VCToolsVersion"), value(env, "WindowsSDKVersion"),
		selected.vcvars, ...fields.map(name => value(msvc, name))];
}

export function wrapperKey(env, run = probe, root = repository, msvc) {
	const { RUNNER_OS, RUNNER_ARCH, CEF_IMAGE, ImageVersion } = env;
	const target = RUNNER_OS + "-" + RUNNER_ARCH;
	if (!["Windows-ARM64", "macOS-X64"].includes(target)) return;
	const windows = RUNNER_OS === "Windows";
	if (hasWrapperOverrides(windows ? "win" : "macos", env)) return;
	// Hash the static library's inputs directly. A missing file must make the
	// probe fail rather than produce a cache key from a partial set of inputs.
	const recipe = [
		"package/scripts/cef-wrapper-recipe.ts",
		"package/scripts/cef-wrapper-cache.mjs",
		"package/src/shared/cef-version.ts",
		...(windows ? ["package/src/shared/windows-build-target.ts", "package/scripts/windows-msvc-environment.mjs"]
			: ["package/scripts/macos-release.js"]),
	].map(path => [path, createHash("sha256").update(readFileSync(join(root, path))).digest("hex")]);
	const tools = windows ? windowsTools(env, run, msvc)
		: [run("cmake", "--version"), run("xcrun", "--find", "clang++"), run("xcrun", "clang++", "--version"),
			run("xcrun", "--sdk", "macosx", "--show-sdk-path"), run("xcrun", "--sdk", "macosx", "--show-sdk-version")];
	if (!tools) return;
	const imageVersion = ImageVersion || (target === "macOS-X64" && run("sw_vers", "-buildVersion"));
	const inputs = [CEF_IMAGE, imageVersion, recipe, ...tools];
	if (!inputs.every(Boolean)) return;
	const digest = createHash("sha256").update(JSON.stringify(inputs)).digest("hex");
	return `cef-wrapper-v1-${target}-${digest}`;
}

if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href === import.meta.url) {
	let key;
	try {
		key = wrapperKey(process.env);
	} catch (error) {
		// The release build can still provision its own CMake on a new image.
		console.warn("CEF wrapper recipe or toolchain probe failed:", error.message);
	}
	if (key) appendFileSync(process.env.GITHUB_OUTPUT, "key=" + key + "\n");
	else console.warn("Missing CEF cache toolchain identity. Using the normal cold build.");
}
