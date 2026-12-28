import test from "node:test";
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync, existsSync } from "node:fs";
import { dirname, join } from "node:path";
import { tmpdir } from "node:os";
import { wrapperKey as probeWrapperKey } from "./key.mjs";
import { restoreWrapper, stageWrapper, wrapperIdentity } from "../../../package/scripts/cef-wrapper-cache.mjs";
import { macosCefRecipe, windowsCefRecipe } from "../../../package/scripts/cef-wrapper-recipe.ts";
import { findVisualStudioInstallation } from "../../../package/scripts/windows-msvc-environment.mjs";
import { MACOS_DEPLOYMENT_TARGET } from "../../../package/scripts/macos-release.js";
import { CEF_VERSION, CHROMIUM_VERSION } from "../../../package/src/shared/cef-version.ts";

const windows = {
	RUNNER_OS: "Windows", RUNNER_ARCH: "ARM64", CEF_IMAGE: "windows-11-arm",
	ImageVersion: "20261224", VCToolsVersion: "14.52", WindowsSDKVersion: "10.0",
};
const mac = { ...windows, RUNNER_OS: "macOS", RUNNER_ARCH: "X64", CEF_IMAGE: "macos-15-intel" };
const tool = (...argv) => argv.join(" ");
function msvcProbe(overrides = {}, installation = "C:\\VS") {
	return {
		find: (arch, env) => findVisualStudioInstallation(arch, env, {
			exists: () => true,
			spawn: (command, args) => {
				assert.ok(args.includes("Microsoft.VisualStudio.Component.VC.Tools.ARM64"));
				return { status: 0, stdout: installation };
			},
		}),
		load: (path, arch, env) => {
			assert.equal(path, installation + "\\VC\\Auxiliary\\Build\\vcvarsall.bat");
			assert.equal(arch, "arm64");
			return { ...env, VSINSTALLDIR: installation + "\\", VSCMD_ARG_TGT_ARCH: "arm64",
				VSCMD_ARG_HOST_ARCH: "x64", VCToolsInstallDir: "C:\\Tools", WindowsSdkDir: "C:\\SDK",
				UCRTVersion: "10.0", UniversalCRTSdkDir: "C:\\SDK", ...overrides };
		},
	};
}
const wrapperKey = (env, run, root) => probeWrapperKey(env, run, root, msvcProbe());

test("main and two release tags share only matching wrapper recipes", () => {
	for (const host of [windows, mac]) {
		const key = wrapperKey(host, tool);
		assert.ok(key);
		for (const GITHUB_REF of ["refs/heads/main", "refs/tags/v1", "refs/tags/v2"]) {
			assert.equal(wrapperKey({ ...host, GITHUB_REF }, tool), key);
		}
		for (const field of ["CEF_IMAGE", "ImageVersion"]) {
			assert.notEqual(wrapperKey({ ...host, [field]: "new" }, tool), key);
		}
		assert.notEqual(wrapperKey(host, () => "new CMake"), key);
		assert.equal(wrapperKey({ ...host, CEF_IMAGE: "" }, tool), undefined);
	}
	assert.notEqual(wrapperKey(windows, tool), wrapperKey({ ...windows, VCToolsVersion: "15.0" }, tool));
	assert.notEqual(wrapperKey(windows, tool), wrapperKey({ ...windows, WindowsSDKVersion: "11" }, tool));
	assert.equal(wrapperKey({ ...windows, VCToolsVersion: "" }, tool), undefined);
	assert.notEqual(wrapperKey(mac, tool), wrapperKey(mac, (cmd, ...args) => cmd === "xcrun" ? "new SDK" : tool(cmd, ...args)));
	assert.equal(wrapperKey({ ...mac, RUNNER_ARCH: "ARM64" }, tool), undefined);
	assert.equal(wrapperKey({ ...windows, RUNNER_ARCH: "X64" }, tool), undefined);
});

test("the Windows cache follows the build's selected CMake, VS installation, toolset and SDK", () => {
	const key = (probe, run = tool) => probeWrapperKey(windows, run, undefined, probe);
	const baseline = key(msvcProbe());
	assert.ok(baseline);
	assert.notEqual(key(msvcProbe({}, "C:\\VS 2")), baseline);
	for (const name of ["VCToolsVersion", "WindowsSDKVersion", "UCRTVersion", "VSCMD_ARG_HOST_ARCH",
		"VCToolsInstallDir", "WindowsSdkDir", "UniversalCRTSdkDir"]) {
		const changed = key(msvcProbe({ [name]: "new" }));
		assert.ok(changed);
		assert.notEqual(changed, baseline, name);
		assert.equal(key(msvcProbe({ [name]: "" })), undefined, name);
	}
	for (const bad of [{ VSCMD_ARG_TGT_ARCH: "x64" }, { VSINSTALLDIR: "C:\\other" }, { CL: "/Od" }]) {
		assert.equal(key(msvcProbe(bad)), undefined);
	}
	assert.equal(key({ find: () => undefined }), undefined);
	const cmake = "C:\\Program Files\\CMake\\cmake.exe";
	const selected = key(msvcProbe(), (cmd, arg) => {
		if (cmd === "where.exe") return cmake + "\r\nC:\\other\\cmake.exe";
		assert.equal(cmd, cmake);
		assert.equal(arg, "--version");
		return "cmake version 4";
	});
	assert.ok(selected);
	assert.notEqual(selected, baseline);
});

test("mutable compiler and SDK overrides bypass the static cache before probing", () => {
	for (const host of [windows, mac]) {
		const platform = host === windows ? ["CL", "_CL_", "cL", "LINK", "_LINK_"]
			: ["SDKROOT", "MACOSX_DEPLOYMENT_TARGET", "ARCHFLAGS"];
		for (const name of ["CC", "CXX", "CFLAGS", "CXXFLAGS", "CPPFLAGS", "LDFLAGS", "AR",
			"CMAKE_TOOLCHAIN_FILE", "CMAKE_GENERATOR", "CMAKE_CXX_COMPILER_LAUNCHER", ...platform]) {
			assert.equal(wrapperKey({ ...host, [name]: "custom" }, assert.fail), undefined, name);
			assert.equal(wrapperKey({ ...host, [name]: "" }, tool), wrapperKey(host, tool), name);
		}
	}
});

test("only the wrapper recipe, archive validation and target inputs invalidate a static library", t => {
	const root = mkdtempSync(join(tmpdir(), "cef inputs "));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const files = [
		["build.ts", []],
		["scripts/cef-wrapper-recipe.ts", [windows, mac]],
		["scripts/cef-wrapper-cache.mjs", [windows, mac]],
		["src/shared/cef-version.ts", [windows, mac]],
		["src/shared/windows-build-target.ts", [windows]],
		["scripts/windows-msvc-environment.mjs", [windows]],
		["scripts/macos-release.js", [mac]],
	];
	for (const [name] of files) {
		const path = join(root, "package", name);
		mkdirSync(dirname(path), { recursive: true });
		writeFileSync(path, readFileSync(new URL("../../../package/" + name, import.meta.url)));
	}
	const invalidate = new Set();
	for (const host of [windows, mac]) {
		const baseline = wrapperKey(host, tool);
		assert.equal(wrapperKey(host, tool, root), baseline);
		for (const [name, affected] of files) {
			const path = join(root, "package", name);
			const original = readFileSync(path);
			writeFileSync(path, name === "build.ts" ? "stageAnotherLibrary();" : "changed input");
			const changed = wrapperKey(host, tool, root) !== baseline;
			assert.equal(changed, affected.includes(host), name);
			if (changed) invalidate.add("package/" + name);
			writeFileSync(path, original);
		}
	}
	// Compare the main push filter with the actual key changes above.
	// A new hashed dependency missing from the fixture also fails the probe.
	const warmer = readFileSync(new URL("../../workflows/cef-cache.yml", import.meta.url), "utf8");
	const push = warmer.match(/^  push:\r?\n((?:    .*\r?\n)+)/m)?.[1] ?? "";
	assert.match(push, /^    branches: \[main\]\r?$/m);
	assert.match(push, /^    paths:\r?$/m);
	const watched = new Set(Array.from(push.matchAll(/^      - ([^\s]+)\r?$/gm), m => m[1]));
	assert.deepEqual(watched, new Set([
		".github/actions/cef-wrapper/action.yml",
		".github/actions/cef-wrapper/key.mjs",
		...invalidate,
	]));
	rmSync(join(root, "package/scripts/cef-wrapper-recipe.ts"));
	assert.throws(() => wrapperKey(windows, tool, root), { code: "ENOENT" });
});

test("the staged wrapper also checks the effective build command and tool paths", () => {
	const recipe = windowsCefRecipe("arm64", "cmake", true);
	const id = (plan = recipe, cmake = "cmake", setup = "vcvarsall.bat") =>
		wrapperIdentity("same-action-key", "same-cef", plan, cmake, setup);
	assert.equal(id(), id({ ...recipe }));
	assert.notEqual(id(), id({ ...recipe, configure: recipe.configure + " -DFLAG=1" }));
	assert.notEqual(id(), id({ ...recipe, build: recipe.build + " --config Debug" }));
	assert.notEqual(id(), id(recipe, "alternate-cmake"));
	assert.notEqual(id(), id(recipe, "cmake", "other-vcvarsall.bat"));
});

test("desktop recipes select the pinned distribution, generator, deployment and wrapper-only build", () => {
	const source = `https://cef-builds.spotifycdn.com/cef_binary_${CEF_VERSION}`;
	const cmake = "C:\\Program Files\\CMake\\bin\\cmake.exe";
	for (const arch of ["arm64", "x64"]) {
		const cpu = arch === "arm64" ? "arm64" : "x86_64";
		const mac = macosCefRecipe(arch);
		assert.equal(mac.url, `${source}+chromium-${CHROMIUM_VERSION}_macos${arch}_minimal.tar.bz2`);
		assert.deepEqual(mac.configure, [`-DPROJECT_ARCH=${cpu}`, `-DCMAKE_OSX_ARCHITECTURES=${cpu}`,
			"-DCMAKE_BUILD_TYPE=Release", `-DCMAKE_OSX_DEPLOYMENT_TARGET=${MACOS_DEPLOYMENT_TARGET}`, ".."]);
		assert.deepEqual([mac.generator, ...mac.build], ["make", "-j8", "libcef_dll_wrapper"]);
		for (const hasVcvars of [false, true]) {
			const win = windowsCefRecipe(arch, cmake, hasVcvars);
			const distribution = arch === "arm64" ? "windowsarm64" : "windows64";
			assert.equal(win.url, `${source}%2Bchromium-${CHROMIUM_VERSION}_${distribution}_minimal.tar.bz2`);
			assert.equal(win.generator, hasVcvars ? "NMake Makefiles" : "Visual Studio 17 2022");
			const prefix = `cd vendors\\cef\\build && "${cmake}"`;
			const platform = hasVcvars ? "" : arch === "arm64" ? " -A ARM64" : " -A x64";
			assert.equal(win.configure, `${prefix} -G "${win.generator}"${platform} -DPROJECT_ARCH=${cpu} -DCEF_USE_SANDBOX=OFF -DCMAKE_BUILD_TYPE=Release ..`);
			const config = hasVcvars ? "" : " --config Release";
			assert.equal(win.build, `${prefix} --build . --target libcef_dll_wrapper${config}`);
		}
	}
});

test("staging survives cleanup and rejects mismatched or damaged archives before linking", t => {
	const root = mkdtempSync(join(tmpdir(), "cef-wrapper-"));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const file = join(root, "wrapper.lib");
	const cache = join(root, "staged");
	const target = join(root, "vendors", "cef", "build", "libcef_dll_wrapper.lib");
	const data = Buffer.from("!<arch>\nfixture");
	writeFileSync(file, data);
	stageWrapper(cache, "arm64/NMake", file);
	rmSync(file);
	assert.equal(restoreWrapper(cache, "arm64/NMake", target), true);
	assert.deepEqual(readFileSync(target), data);
	rmSync(join(root, "vendors"), { recursive: true });
	assert.equal(restoreWrapper(cache, "x64/NMake", target), false);
	assert.equal(restoreWrapper(cache, "arm64/VS", target), false);
	writeFileSync(join(cache, "wrapper"), "!<arch>\ndamaged");
	assert.equal(restoreWrapper(cache, "arm64/NMake", target), false);
	writeFileSync(join(cache, "manifest.json"), "{");
	assert.equal(restoreWrapper(cache, "arm64/NMake", target), false);
	assert.equal(existsSync(target), false);
	writeFileSync(file, "an error page");
	assert.throws(() => stageWrapper(cache, "arm64/NMake", file), /Invalid CEF/);
});

test("only the main warmer saves a wrapper, outside the vendor cleanup tree", () => {
	const warmer = readFileSync(new URL("../../workflows/cef-cache.yml", import.meta.url), "utf8");
	const action = readFileSync(new URL("action.yml", import.meta.url), "utf8");
	assert.match(warmer, /if: github.ref == 'refs\/heads\/main'/);
	assert.doesNotMatch(warmer, /pull_request|workflow_run/);
	assert.match(warmer, /--vendor-cef-only[\s\S]*actions\/cache\/save@/);
	assert.match(action, /actions\/cache\/restore@/);
	assert.doesNotMatch(action, /cache\/save@|restore-keys:/);
	for (const source of [action, warmer]) assert.match(source, /path: \.ci-cef-wrapper/);
});
