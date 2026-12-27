import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { appendFileSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const repository = fileURLToPath(new URL("../../../", import.meta.url));
const probe = (cmd, ...args) => execFileSync(cmd, args, { encoding: "utf8" }).trim();

export function wrapperKey(env, run = probe, root = repository) {
	const { RUNNER_OS, RUNNER_ARCH, CEF_IMAGE, ImageVersion } = env;
	const target = RUNNER_OS + "-" + RUNNER_ARCH;
	if (!["Windows-ARM64", "macOS-X64"].includes(target)) return;
	// Hash the static library's inputs directly. A missing file must make the
	// probe fail rather than produce a cache key from a partial set of inputs.
	const recipe = [
		"package/scripts/cef-wrapper-recipe.ts",
		"package/scripts/cef-wrapper-cache.mjs",
		"package/src/shared/cef-version.ts",
		RUNNER_OS === "Windows" ? "package/src/shared/windows-build-target.ts" : "package/scripts/macos-release.js",
	].map(path => [path, createHash("sha256").update(readFileSync(join(root, path))).digest("hex")]);
	const tools = target === "Windows-ARM64"
		? [env.VCToolsVersion, env.WindowsSDKVersion]
		: [run("xcrun", "clang++", "--version"), run("xcrun", "--sdk", "macosx", "--show-sdk-version")];
	const imageVersion = ImageVersion || (target === "macOS-X64" && run("sw_vers", "-buildVersion"));
	const inputs = [CEF_IMAGE, imageVersion, recipe, run("cmake", "--version"), ...tools];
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
