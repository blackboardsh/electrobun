#!/usr/bin/env node

import { closeSync, openSync, readSync, readFileSync, readdirSync, realpathSync, statSync } from "node:fs";
import { dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { validateNativeDevkitManifest } from "./validate-native-devkit.mjs";
import { assertWindowsBinaryArchitecture } from "./windows-binary-architecture.mjs";
import { assertMachOArchitecture, verifyMachODeploymentTarget } from "./verify-macho-deployment-target.js";
import { zigCompilerHostArchitecture } from "./zig-compiler-host.mjs";

const packageRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const manifestOperatingSystems = { darwin: "macos", linux: "linux", win32: "win" };
const sourceRuntimeKeys = new Set(["main", "preloadFull", "preloadSandboxed"]);
const machoMagic = new Set([0xfeedface, 0xfeedfacf, 0xcefaedfe, 0xcffaedfe,
	0xcafebabe, 0xcafebabf, 0xbebafeca, 0xbfbafeca]);

function targetOptions({ platform = process.platform, arch } = {}) {
	if (!Object.hasOwn(manifestOperatingSystems, platform)) throw new Error(`Unsupported native platform: ${platform}`);
	arch ??= zigCompilerHostArchitecture({ platform });
	if (arch !== "x64" && arch !== "arm64") throw new Error(`Unsupported native architecture: ${arch}`);
	return { platform, arch };
}

function containedPath(root, path) {
	const absolute = realpathSync(path);
	const suffix = relative(root, absolute);
	if (suffix === ".." || suffix.startsWith(`..${sep}`) || isAbsolute(suffix)) {
		throw new Error(`Path escapes artifact root: ${path}`);
	}
	return absolute;
}

function header(path, length = 64) {
	const descriptor = openSync(path, "r");
	try {
		const bytes = Buffer.alloc(length);
		return bytes.subarray(0, readSync(descriptor, bytes, 0, length, 0));
	} finally {
		closeSync(descriptor);
	}
}

// ELF ABI/version-symbol validation does not establish CPU architecture. Inspect
// ELFCLASS64, byte order and e_machine separately before executing native apps.
export function assertElfBinaryArchitecture(path, expectedArch) {
	if (expectedArch !== "x64" && expectedArch !== "arm64") throw new Error(`Unsupported ELF architecture: ${expectedArch}`);
	const bytes = header(path);
	if (bytes.length !== 64 || bytes.readUInt32BE(0) !== 0x7f454c46 ||
		bytes[4] !== 2 || bytes[5] !== 1 || bytes[6] !== 1 ||
		bytes.readUInt32LE(20) !== 1 || bytes.readUInt16LE(52) !== 64 ||
		![2, 3].includes(bytes.readUInt16LE(16))) {
		throw new Error(`Expected a 64-bit little-endian ELF executable or shared library: ${path}`);
	}
	const machine = bytes.readUInt16LE(18);
	const actual = { 62: "x64", 183: "arm64" }[machine];
	if (actual !== expectedArch) throw new Error(`Expected ${expectedArch} ELF, found ${actual ?? `machine ${machine}`}: ${path}`);
}

function nativeFormat(bytes) {
	if (bytes.length >= 2 && bytes.readUInt16LE(0) === 0x5a4d) return "win32";
	if (bytes.length < 4) return null;
	const magic = bytes.readUInt32BE(0);
	if (magic === 0x7f454c46) return "linux";
	if (machoMagic.has(magic)) return "darwin";
	return null;
}

function verifyBinary(path, { platform, arch }) {
	if (!statSync(path).isFile()) throw new Error(`Expected native binary file: ${path}`);
	if (platform === "win32") assertWindowsBinaryArchitecture(path, arch);
	else if (platform === "linux") assertElfBinaryArchitecture(path, arch);
	else assertMachOArchitecture(verifyMachODeploymentTarget(path), arch, path);
}

// Node platform names are used here; the devkit manifest uses macos/linux/win.
// requiredPaths are relative to directory and ensure specific app entrypoints
// cannot disappear or become text while unrelated native libraries still pass.
export function verifyNativeBinaries(directory, options = {}) {
	const target = targetOptions(options);
	const root = realpathSync(resolve(directory));
	if (!statSync(root).isDirectory()) throw new Error(`Expected native artifact directory: ${root}`);
	const paths = new Set();
	for (const path of options.requiredPaths ?? []) {
		if (typeof path !== "string" || !path || isAbsolute(path) || path.includes("\\") ||
			path.split("/").some(part => !part || part === "." || part === "..")) {
			throw new Error(`Required binary path must be relative to artifact root: ${path}`);
		}
		const absolute = containedPath(root, resolve(root, path));
		verifyBinary(absolute, target);
		paths.add(absolute);
	}
	const visited = new Set();
	function visit(path) {
		const absolute = containedPath(root, path);
		if (visited.has(absolute)) return;
		visited.add(absolute);
		const stat = statSync(absolute);
		if (stat.isDirectory()) {
			for (const entry of readdirSync(absolute).sort()) visit(join(absolute, entry));
		} else if (stat.isFile()) {
			const format = nativeFormat(header(absolute, 4));
			const nativeFilename = /\.(?:exe|dll|dylib|so(?:\.\d+)*)$/i.test(path);
			if (!format && !nativeFilename) return;
			if (format && format !== target.platform) throw new Error(`Expected ${target.platform} binary, found ${format}: ${path}`);
			verifyBinary(absolute, target);
			paths.add(absolute);
		} else throw new Error(`Unsupported artifact file type: ${path}`);
	}
	visit(root);
	if (paths.size === 0) throw new Error(`No native binaries found in ${root}`);
	return { root, ...target, count: paths.size, paths: [...paths] };
}

function declaredLayoutPaths(manifest) {
	const { runtime, sdks } = manifest.layout;
	const files = [
		...Object.values(runtime).flat(),
		sdks.javascript.main, sdks.javascript.browser, sdks.javascript.config,
		...Object.values(sdks.javascript.exports), sdks.zig.entrypoint,
		sdks.go.manifest, sdks.rust.manifest, sdks.odin.entrypoint,
		// These SDK manifests name their package roots, not the source file
		// projected by the release builder. Require the current source contract.
		`${sdks.go.root}/electrobun.go`, `${sdks.rust.root}/electrobun.rs`,
	];
	const directories = [
		...Object.values(sdks).map(sdk => sdk.root),
		sdks.javascript.preload, sdks.odin.collection,
	];
	return { files: new Set(files), directories: new Set(directories) };
}

export function verifyArchitectureDevkit(directory = join(packageRoot, "dist"), options = {}) {
	const target = targetOptions(options);
	const root = realpathSync(resolve(directory));
	containedPath(root, join(root, "native-devkit.json"));
	const expectedVersion = JSON.parse(readFileSync(options.packageJsonPath ?? join(packageRoot, "package.json"), "utf8")).version;
	const manifest = validateNativeDevkitManifest({
		coreRoot: root, expectedVersion,
		expectedTarget: { os: manifestOperatingSystems[target.platform], arch: target.arch },
	});
	const declared = declaredLayoutPaths(manifest);
	for (const [kind, paths] of Object.entries(declared)) {
		for (const path of paths) {
			const absolute = containedPath(root, resolve(root, path));
			const stat = statSync(absolute);
			if (kind === "files" ? !stat.isFile() : !stat.isDirectory()) {
				throw new Error(`Expected ${kind === "files" ? "file" : "directory"} for devkit projection: ${path}`);
			}
		}
	}
	const paths = new Set(Object.entries(manifest.layout.runtime)
		.filter(([key]) => !sourceRuntimeKeys.has(key)).flatMap(([, value]) => value));
	for (const path of paths) verifyBinary(containedPath(root, resolve(root, path)), target);
	return { root, ...target, version: manifest.product.version, count: paths.size, manifest };
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
	try {
		const { values, positionals } = parseArgs({
			options: { "binaries-only": { type: "boolean" }, help: { type: "boolean" } },
			allowPositionals: true,
		});
		const usage = "Usage: node scripts/verify-architecture-devkit.mjs [dist] | --binaries-only <directory>";
		if (values.help) console.log(usage);
		else {
			if (positionals.length > 1 || (values["binaries-only"] && positionals.length !== 1)) throw new Error(usage);
			const result = values["binaries-only"]
				? verifyNativeBinaries(positionals[0]) : verifyArchitectureDevkit(positionals[0]);
			console.log(`Verified ${result.count} native binaries for ${result.platform}-${result.arch}${result.version ? ` devkit ${result.version}` : ""}: ${result.root}`);
		}
	} catch (error) {
		console.error(error instanceof Error ? error.message : error);
		process.exitCode = 1;
	}
}
