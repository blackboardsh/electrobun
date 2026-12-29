import type { NativeDevkitTarget } from "./native-devkit-manifest";

// Odin is pre-1.0. Keep the vendored compiler and the devkit default on the
// same tested tag. Hutch handles explicit build.odin.version pins separately.
export const ODIN_VERSION = "dev-2026-12a";
const ODIN_COMPAT_VERSION = "dev-2026-07a";

export function odinReleaseForTarget({ os, arch }: NativeDevkitTarget) {
	// Windows ARM64 has no upstream toolchain. Keep its existing manifest
	// metadata and omit the download.
	if (os === "win" && arch === "arm64") {
		return { version: ODIN_COMPAT_VERSION, assetName: null };
	}
	// December omits Intel Mac and its arm64 compiler and LLVM declare macOS
	// 16 and 26 minimums. July keeps macOS 15 hosts and macOS 14 app targets.
	const version = os === "macos" ? ODIN_COMPAT_VERSION : ODIN_VERSION;
	const platform = os === "win" ? "windows" : os;
	const cpu = arch === "arm64" ? "arm64" : "amd64";
	const suffix = version === "dev-2026-12a" ? "-christmas" : "";
	const extension = os === "win" ? "zip" : "tar.gz";
	return { version, assetName: `odin-${platform}-${cpu}-${version}${suffix}.${extension}` };
}
