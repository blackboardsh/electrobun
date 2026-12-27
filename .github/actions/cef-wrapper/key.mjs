import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { appendFileSync } from "node:fs";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";

export function wrapperKey(env, run = (cmd, ...args) => execFileSync(cmd, args, { encoding: "utf8" }).trim()) {
	const { RUNNER_OS, RUNNER_ARCH, CEF_IMAGE, CEF_RECIPE, ImageVersion } = env;
	const target = RUNNER_OS + "-" + RUNNER_ARCH;
	if (!["Windows-ARM64", "macOS-X64"].includes(target)) return;
	const tools = target === "Windows-ARM64"
		? [env.VCToolsVersion, env.WindowsSDKVersion]
		: [run("xcrun", "clang++", "--version"), run("xcrun", "--sdk", "macosx", "--show-sdk-version")];
	const imageVersion = ImageVersion || (target === "macOS-X64" && run("sw_vers", "-buildVersion"));
	const inputs = [CEF_IMAGE, imageVersion, CEF_RECIPE, run("cmake", "--version"), ...tools];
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
		console.warn("CEF wrapper toolchain probe failed:", error.message);
	}
	if (key) appendFileSync(process.env.GITHUB_OUTPUT, "key=" + key + "\n");
	else console.warn("Missing CEF cache toolchain identity. Using the normal cold build.");
}
