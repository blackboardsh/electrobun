#!/usr/bin/env node

import { execFileSync } from "child_process";
import fs from "fs";
import path from "path";
import { fileURLToPath } from "url";
import process from "process";
import { MACOS_DEPLOYMENT_TARGET } from "./macos-release.js";
import { validateCoreEntries, validateNativeDevkitManifest } from "./validate-native-devkit.mjs";
import { parseAppCottontailVersion } from "./verify-release-toolchain.mjs";
import { validateWindowsReleaseArchitecture } from "./windows-binary-architecture.mjs";
import { systemTarBinary } from "./windows-tar.mjs";
import { stageSparkShaders } from "./stage-spark-shaders.mjs";
import { verifySparkArchive, verifySparkExports, verifySparkFiles } from "./verify-spark-devkit.mjs";
import { selectHutchBinary } from "./hutch-launcher.mjs";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

const platform = process.platform;
const arch = process.env.ELECTROBUN_BUILD_ARCH || process.arch;
if (!["x64", "arm64"].includes(arch)) throw new Error(`Unsupported build architecture: ${arch}`);
if (platform !== "win32" && arch !== process.arch) throw new Error("Cross-compilation is currently supported only on Windows");

// Map Node.js platform/arch to our naming
const platformMap = {
	darwin: "darwin",
	linux: "linux",
	win32: "win",
};

const archMap = {
	x64: "x64",
	arm64: "arm64",
};

const platformName = platformMap[platform] || platform;
const archName = archMap[arch] || arch;
const devkitTarget = {
	os: platform === "darwin" ? "macos" : platform === "win32" ? "win" : "linux",
	arch: archName,
};
const packageMetadata = JSON.parse(
	fs.readFileSync(path.join(__dirname, "..", "package.json"), "utf8"),
);

console.log(`Packaging Electrobun for ${platformName}-${archName}...`);

console.log("Building full release...");
try {
	const hutchBinary = selectHutchBinary();
	execFileSync(hutchBinary, ["build.ts", "--release", "--core-only", `--arch=${archName}`], {
		cwd: path.join(__dirname, ".."),
		stdio: "inherit",
	});
} catch (error) {
	console.error("Build failed:", error.message);
	process.exit(1);
}

// Create separate tarballs for core binaries and CEF.
const distPath = path.join(__dirname, "..", "dist");
const coreOutputFile = path.join(
	__dirname,
	"..",
	`electrobun-core-${platformName}-${archName}.tar.gz`,
);
const cefOutputFile = path.join(
	__dirname,
	"..",
	`electrobun-cef-${platformName}-${archName}.tar.gz`,
);

// Check if dist exists
if (!fs.existsSync(distPath)) {
	console.error("Error: dist directory not found");
	process.exit(1);
}

// Fail fast on stale SDK metadata before building the Spark runners.
const manifest = validateNativeDevkitManifest({
	coreRoot: distPath,
	expectedVersion: packageMetadata.version,
	expectedTarget: devkitTarget,
	expectedAppCottontailVersion: parseAppCottontailVersion(
		fs.readFileSync(path.join(__dirname, "..", "src", "shared", "cottontail-version.ts"), "utf8"),
	),
});
console.log("Validation passed: native devkit manifest matches release contents");

// Verify the shared translation before compiling it into the Metal runners.
// Use the staged SDK copy, never the unverified download.
const zig = manifest.layout.sdks.zig.root;
const sdk = path.join(distPath, zig);
const shaders = stageSparkShaders(sdk, process.env.ELECTROBUN_SPARK_SHADERS);

// Keep the host-side AssemblyScript compiler in the devkit. Hutch selects
// one runner at package time and leaves the compiler out of applications.
const packageRoot = path.join(__dirname, "..");
execFileSync(platform === "win32" ? "python" : "python3", [
	"src/hop/native/build-target.py",
	"--arch", archName === "arm64" ? "aarch64" : "x86_64",
	"--stage-devkit", distPath,
	"--ui-shaders", path.join(sdk, "spark-native/shaders"),
], {
	cwd: packageRoot,
	stdio: "inherit",
	env: { ...process.env, ZIG: path.join(packageRoot, "vendors", "zig", platform === "win32" ? "zig.exe" : "zig") },
});

if (platform === "darwin") {
	if (process.env.ELECTROBUN_MACOS_SYMBOLS_DIR) {
		const { stageMacSymbols } = await import("./macos-release-symbols.mjs");
		stageMacSymbols(distPath, process.env.ELECTROBUN_MACOS_SYMBOLS_DIR);
	}
	const deploymentVerifier = path.join(
		__dirname,
		"verify-macho-deployment-target.js",
	);
	execFileSync(process.execPath, [deploymentVerifier, `--arch=${archName}`, distPath], {
		stdio: "inherit",
	});
	console.log(
		`Verified all release Mach-O files support macOS ${MACOS_DEPLOYMENT_TARGET} ${archName}`,
	);

	const verifier = path.join(__dirname, "verify-macho-code-signing.js");
	const signedRuntimeArtifacts = [
		"launcher", "extractor", "headless-installer", "libasar.dylib", "libElectrobunCore.dylib",
		"libElectrobunSidecars.dylib", "spark-worker", "spark-compact", "spark-compact-fast",
	].map(filename => path.join(distPath, filename));
	execFileSync(process.execPath, [verifier, ...signedRuntimeArtifacts], {
		stdio: "inherit",
	});
}

if (platform === "linux") {
	if (process.env.ELECTROBUN_LINUX_SYMBOLS_DIR) {
		const { stageLinuxSymbols } = await import("./linux-release-symbols.mjs");
		const files = stageLinuxSymbols(distPath, process.env.ELECTROBUN_LINUX_SYMBOLS_DIR, { arch: archName });
		for (const { name, originalBytes, bytes } of files) {
			console.log(`Staged ${name} without ${originalBytes - bytes} bytes of symbol data`);
		}
	}
	const verifier = path.join(__dirname, "verify-linux-elf-abi.js");
	execFileSync(process.execPath, [verifier, distPath], {
		stdio: "inherit",
	});
	console.log(
		"Verified all release ELF files support the Ubuntu 24.04 ABI baseline",
	);
}

if (platform === "win32") {
	const count = validateWindowsReleaseArchitecture(distPath, archName);
	if (count === 0) throw new Error("Windows release contains no PE binaries");
	console.log(`Verified ${count} Windows ${archName} executables and DLLs`);
}

// Use the same native tar as archive verification. MSYS tar treats an
// absolute Windows drive letter as a remote host.
function createTarGz(tarGzPath, cwd, entries) {
	execFileSync(systemTarBinary(), ["-czf", tarGzPath, "--", ...entries], { cwd });
}

async function createTarballs() {
	// Validate that we have platform-specific binaries, not just npm files
	const expectedBinaries = [platform === "win32" ? "launcher.exe" : "launcher"];

	const missingBinaries = expectedBinaries.filter(
		(binary) => !fs.existsSync(path.join(distPath, binary)),
	);

	if (missingBinaries.length > 0) {
		console.error(
			`Error: Missing expected binaries in dist/: ${missingBinaries.join(", ")}`,
		);
		console.error("This suggests the build failed or was incomplete.");
		console.error("Contents of dist/:");
		if (fs.existsSync(distPath)) {
			fs.readdirSync(distPath).forEach((file) => console.error(`  ${file}`));
		} else {
			console.error("  (dist directory does not exist)");
		}
		process.exit(1);
	}

	console.log("Validation passed: Found expected platform binaries in dist/");

	// 1. Create the Electrobun platform runtime tarball. Hutch and Cottontail
	// are versioned and distributed independently.
	const coreFiles = fs
		.readdirSync(distPath)
		.filter((file) => file !== "cef");

	validateCoreEntries(distPath, coreFiles);
	verifySparkExports(distPath, manifest);
	const sparkFiles = verifySparkFiles(distPath, manifest);
	for (const file of shaders) sparkFiles.add(zig + "/" + file);
	if (coreFiles.length > 0) {
		console.log(`Creating core binaries tarball: ${coreOutputFile}`);

		createTarGz(coreOutputFile, distPath, coreFiles);
		verifySparkArchive(coreOutputFile, sparkFiles);

		const coreStats = fs.statSync(coreOutputFile);
		const coreSizeMB = (coreStats.size / 1024 / 1024).toFixed(2);
		console.log(`Core binaries tarball size: ${coreSizeMB} MB`);
	}

	// 2. Create CEF tarball if CEF directory exists
	const cefPath = path.join(distPath, "cef");
	if (fs.existsSync(cefPath)) {
		console.log(`Creating CEF tarball: ${cefOutputFile}`);

		createTarGz(cefOutputFile, distPath, ["cef"]);

		const cefStats = fs.statSync(cefOutputFile);
		const cefSizeMB = (cefStats.size / 1024 / 1024).toFixed(2);
		console.log(`CEF tarball size: ${cefSizeMB} MB`);
	} else {
		console.log("No CEF directory found, skipping CEF tarball");
	}
}

createTarballs().catch((err) => {
	console.error("Error creating tarballs:", err);
	process.exit(1);
});
