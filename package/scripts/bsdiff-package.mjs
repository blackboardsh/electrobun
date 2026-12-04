import { copyFileSync, statSync } from "node:fs";
import { join } from "node:path";

// The Linux ARM producer statically links OpenMP; the other releases use the
// serial libsais backend. Keep each producer's notices beside the devkit CLI.
export function bsdiffPackageFiles(platform, arch) {
	const extension = platform === "win" ? ".exe" : "";
	return [
		`bsdiff${extension}`,
		`bspatch${extension}`,
		"LICENSE.libsais",
		...(platform === "linux" && arch === "arm64" ? ["LICENSE.openmp"] : []),
	];
}

export function missingBsdiffPackageFiles(directory, platform, arch) {
	return bsdiffPackageFiles(platform, arch).filter((filename) => {
		try {
			const stat = statSync(join(directory, filename));
			return !stat.isFile() || stat.size === 0;
		} catch (error) {
			if (error.code === "ENOENT" || error.code === "ENOTDIR") return true;
			throw error;
		}
	});
}

export function stageBsdiffPackage(source, destination, platform, arch) {
	const missing = missingBsdiffPackageFiles(source, platform, arch);
	if (missing.length) {
		throw new Error(`Incomplete zig-bsdiff package: ${missing.join(", ")}`);
	}
	for (const filename of bsdiffPackageFiles(platform, arch)) {
		copyFileSync(join(source, filename), join(destination, filename));
	}
}
