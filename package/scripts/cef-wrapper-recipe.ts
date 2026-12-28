// The static CEF cache fingerprints this recipe separately from the native
// wrapper, process helper and other release products built in build.ts.
import { CEF_VERSION, CHROMIUM_VERSION, DEFAULT_CEF_VERSION_STRING } from "../src/shared/cef-version.ts";
import { windowsBuildTarget } from "../src/shared/windows-build-target.ts";
import { MACOS_DEPLOYMENT_TARGET, macosNativeArchitecture } from "./macos-release.js";

const source = "https://cef-builds.spotifycdn.com/cef_binary_";
const target = "libcef_dll_wrapper";

export function macosCefRecipe(arch: "arm64" | "x64") {
	const buildArch = macosNativeArchitecture(arch);
	const distribution = arch === "arm64" ? "macosarm64" : "macosx64";
	return {
		platform: "macos" as const,
		url: `${source}${DEFAULT_CEF_VERSION_STRING}_${distribution}_minimal.tar.bz2`,
		generator: "make",
		configure: [
			`-DPROJECT_ARCH=${buildArch}`,
			`-DCMAKE_OSX_ARCHITECTURES=${buildArch}`,
			"-DCMAKE_BUILD_TYPE=Release",
			`-DCMAKE_OSX_DEPLOYMENT_TARGET=${MACOS_DEPLOYMENT_TARGET}`,
			"..",
		],
		build: ["-j8", target],
	};
}

export function windowsCefRecipe(arch: "arm64" | "x64", cmake: string, hasVcvars: boolean) {
	const windows = windowsBuildTarget(arch);
	// MSVC Build Tools can provide vcvarsall without a discoverable IDE.
	const generator = hasVcvars ? "NMake Makefiles" : "Visual Studio 17 2022";
	const generatorArgs = hasVcvars ? `-G "${generator}"` : `-G "${generator}" -A ${windows.cmake}`;
	const projectArch = arch === "arm64" ? "arm64" : "x86_64";
	const command = `cd vendors\\cef\\build && "${cmake}"`;
	return {
		platform: "win" as const,
		url: `${source}${CEF_VERSION}%2Bchromium-${CHROMIUM_VERSION}_${windows.cef}_minimal.tar.bz2`,
		generator,
		configure: `${command} ${generatorArgs} -DPROJECT_ARCH=${projectArch} -DCEF_USE_SANDBOX=OFF -DCMAKE_BUILD_TYPE=Release ..`,
		// Visual Studio is multi-config and ignores CMAKE_BUILD_TYPE.
		build: `${command} --build . --target ${target}${hasVcvars ? "" : " --config Release"}`,
	};
}
