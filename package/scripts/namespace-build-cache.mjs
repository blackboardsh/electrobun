#!/usr/bin/env node
// Namespace mounts vendors itself; invalidation must only remove its children.
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, lstatSync, mkdirSync, readFileSync, readdirSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { performance } from "node:perf_hooks";
import { fileURLToPath } from "node:url";
import { stripVTControlCharacters } from "node:util";

export const VENDOR_INPUTS = [
	"package/build.ts",
	"package/src/shared/build-dependencies.ts",
	"package/src/shared/cef-version.ts",
	"package/src/shared/rust-version.ts",
	"package/src/shared/go-version.ts",
	"package/src/shared/odin-version.ts",
];
export const METADATA_FILENAME = ".electrobun-ci-cache.json";
// Keep the existing Linux input list and serialization unchanged.
const DESKTOP_VENDOR_INPUTS = [...VENDOR_INPUTS, "package/scripts/cef-wrapper-recipe.ts"];
export const MACOS_VENDOR_INPUTS = [...DESKTOP_VENDOR_INPUTS, "package/scripts/macos-release.js"];
export const WINDOWS_VENDOR_INPUTS = [...DESKTOP_VENDOR_INPUTS, "package/scripts/windows-msvc-environment.mjs",
	"package/src/shared/windows-build-target.ts"];
const MACOS_IDENTITY_KEYS = ["arch", "osVersion", "osBuild", "developerDir", "xcode", "clang", "clangPath", "sdkPath", "sdkVersion", "sdkBuild", "cmake"];
const WINDOWS_IDENTITY_KEYS = ["arch", "osBuild", "msvcToolset", "compilerVersion", "linkerVersion", "windowsSdk", "ucrtVersion", "cmake", "cmakeGenerator", "tarVersion", "tarSha256"];
const DESKTOP_LAYOUT = "per-project-compiler-v2";
export const DESKTOP_LOCAL_CACHE = ".zig-cache/compiler";
const LOCAL_COMPILER_PROJECTS = ["core", "ui-core", "launcher", "extractor"];
const SCHEMA = 1;
const repository = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const sha256 = (value) => createHash("sha256").update(value).digest("hex");
const bounded = (value, length) => typeof value === "string" ? value.slice(0, length) : "";

function toolOutput(tool, args = ["--version"], timeout = 10_000) {
	return execFileSync(tool, args, {
		encoding: "utf8", timeout, maxBuffer: 64 * 1024,
		stdio: ["ignore", "pipe", "ignore"],
	}).trim();
}
const toolVersion = (tool) => toolOutput(tool);

export function collectWindowsIdentity({
	command = "pwsh",
	args = ["-NoLogo", "-NoProfile", "-File",
		join(repository, ".github/actions/namespace-build-cache/windows-cache.ps1"), "-Mode", "identity"],
	timeout = 120_000,
} = {}) {
	let output;
	try {
		output = execFileSync(command, args, {
			encoding: "utf8", timeout, maxBuffer: 64 * 1024,
			stdio: ["ignore", "pipe", "pipe"],
		});
	} catch (error) {
		// These explicit identity probes report compiler/setup failures. Keep
		// their diagnostic bounded without logging the environment, arguments,
		// successful probe output, or Node's full child-process error object.
		const bytes = Buffer.from(stripVTControlCharacters(String(error.stderr || ""))
			.replace(/[\x00-\x08\x0b-\x1f\x7f]/g, ""), "utf8");
		const diagnostic = bytes.subarray(0, 8192).toString("utf8").trim();
		const status = Number.isInteger(error.status) ? `exit ${error.status}` : error.code || error.signal || "unknown failure";
		throw new Error(`Windows cache identity command failed (${status})${diagnostic ? `:\n${diagnostic}` : ""}${bytes.length > 8192 ? "\n[stderr truncated]" : ""}`);
	}
	return JSON.parse(output);
}

export function collectSystemIdentity() {
	if (process.platform === "darwin") {
		const clangPath = toolOutput("xcrun", ["--sdk", "macosx", "--find", "clang"]);
		return {
			platform: "darwin", arch: process.arch,
			osVersion: toolOutput("sw_vers", ["-productVersion"]),
			osBuild: toolOutput("sw_vers", ["-buildVersion"]),
			developerDir: realpathSync(process.env.DEVELOPER_DIR || toolOutput("xcode-select", ["-p"])),
			xcode: toolOutput("xcodebuild", ["-version"]),
			clangPath: realpathSync(clangPath), clang: toolVersion(clangPath),
			sdkPath: realpathSync(toolOutput("xcrun", ["--sdk", "macosx", "--show-sdk-path"])),
			sdkVersion: toolOutput("xcrun", ["--sdk", "macosx", "--show-sdk-version"]),
			sdkBuild: toolOutput("xcrun", ["--sdk", "macosx", "--show-sdk-build-version"]),
			cmake: toolVersion("cmake"),
		};
	}
	if (process.platform === "win32") {
		return collectWindowsIdentity();
	}
	if (process.platform !== "linux") throw new Error(`Unsupported Namespace cache platform: ${process.platform}`);
	return {
		arch: process.arch,
		osRelease: readFileSync("/etc/os-release", "utf8"),
		gcc: toolVersion("gcc"),
		gxx: toolVersion("g++"),
		cmake: toolVersion("cmake"),
	};
}

export function vendorFingerprint(repositoryRoot, identity) {
	const platform = identity.platform || "linux";
	if (platform === "darwin" || platform === "win32") {
		const keys = platform === "darwin" ? MACOS_IDENTITY_KEYS : WINDOWS_IDENTITY_KEYS;
		for (const key of keys) {
			if (typeof identity[key] !== "string" || !identity[key].trim()) throw new Error(`Missing vendor cache identity: ${key}`);
		}
		if (platform === "win32" && !/^[a-f0-9]{64}$/.test(identity.tarSha256)) throw new Error("Invalid native tar identity");
		const inputs = platform === "darwin" ? MACOS_VENDOR_INPUTS : WINDOWS_VENDOR_INPUTS;
		return sha256(JSON.stringify({
			schema: SCHEMA, platform, layout: DESKTOP_LAYOUT,
			identity: Object.fromEntries(keys.map((key) => [key, identity[key]])),
			inputs: inputs.map((path) => [path, sha256(readFileSync(join(repositoryRoot, path)))]),
		}));
	}
	if (platform !== "linux") throw new Error(`Unsupported Namespace cache platform: ${platform}`);
	for (const key of ["arch", "osRelease", "gcc", "gxx", "cmake"]) {
		if (typeof identity[key] !== "string" || !identity[key]) {
			throw new Error(`Missing vendor cache identity: ${key}`);
		}
	}
	return sha256(JSON.stringify({
		schema: SCHEMA,
		arch: identity.arch, osRelease: identity.osRelease,
		gcc: identity.gcc, gxx: identity.gxx, cmake: identity.cmake,
		inputs: VENDOR_INPUTS.map((path) => [path, sha256(readFileSync(join(repositoryRoot, path)))]),
	}));
}

function provenanceFromEnvironment(environment) {
	if (!["build", "vm"].includes(environment.ELECTROBUN_CACHE_JOB)) {
		throw new Error("ELECTROBUN_CACHE_JOB must be build or vm");
	}
	return {
		ref: bounded(environment.ELECTROBUN_CACHE_REF || environment.GITHUB_REF, 256),
		sha: bounded(environment.ELECTROBUN_CACHE_SHA || environment.GITHUB_SHA, 128),
		runId: bounded(environment.GITHUB_RUN_ID, 64),
		runAttempt: bounded(environment.GITHUB_RUN_ATTEMPT, 32),
		jobFamily: environment.ELECTROBUN_CACHE_JOB,
	};
}

function validProvenance(value) {
	return value && typeof value === "object" &&
		[["ref", 256], ["sha", 128], ["runId", 64], ["runAttempt", 32]].every(([key, limit]) =>
			typeof value[key] === "string" && value[key].length <= limit) &&
		["build", "vm"].includes(value.jobFamily);
}

function selectProvenance(value) {
	return { ref: value.ref, sha: value.sha, runId: value.runId, runAttempt: value.runAttempt, jobFamily: value.jobFamily };
}

function readMetadata(path) {
	try {
		const stat = lstatSync(path);
		if (!stat.isFile() || stat.size > 16 * 1024) return { reason: "malformed-metadata" };
		const value = JSON.parse(readFileSync(path, "utf8"));
		if (!value || value.schema !== SCHEMA || !/^[a-f0-9]{64}$/.test(value.fingerprint) ||
			!["prepared", "complete"].includes(value.status) ||
			!validProvenance(value.preparedBy) ||
			(value.lastSuccess !== null && !validProvenance(value.lastSuccess))) {
			return { reason: "malformed-metadata" };
		}
		if (value.status === "complete" && value.lastSuccess === null) return { reason: "malformed-metadata" };
		return { value: {
			schema: SCHEMA, status: value.status, fingerprint: value.fingerprint,
			preparedBy: selectProvenance(value.preparedBy),
			lastSuccess: value.lastSuccess && selectProvenance(value.lastSuccess),
		} };
	} catch (error) {
		return { reason: error.code === "ENOENT" ? "missing-metadata" : "malformed-metadata" };
	}
}

function writeMetadata(path, value) {
	const temporary = `${path}.tmp-${process.pid}`;
	// Remove any stale child symlink before opening the temporary metadata file.
	rmSync(temporary, { force: true });
	writeFileSync(temporary, `${JSON.stringify(value)}\n`, { flag: "wx" });
	renameSync(temporary, path);
}

export function cachedPaths(repositoryRoot, homeDirectory = homedir(), environment = process.env, platform = "linux") {
	if (platform !== "linux" && (!environment.ZIG_GLOBAL_CACHE_DIR || !isAbsolute(environment.ZIG_GLOBAL_CACHE_DIR))) {
		throw new Error("Desktop compiler caching requires an absolute ZIG_GLOBAL_CACHE_DIR");
	}
	if (platform !== "linux" && environment.ZIG_LOCAL_CACHE_DIR !== DESKTOP_LOCAL_CACHE) {
		throw new Error(`Desktop compiler caching requires ZIG_LOCAL_CACHE_DIR=${DESKTOP_LOCAL_CACHE}`);
	}
	return [
		{ name: "vendors", path: join(repositoryRoot, "package/vendors") },
		{ name: "zig-global", path: platform === "linux"
			? join(environment.XDG_CACHE_HOME || join(homeDirectory, ".cache"), "zig") : environment.ZIG_GLOBAL_CACHE_DIR },
		...LOCAL_COMPILER_PROJECTS.map((name) => ({
			name: `zig-${name}`, path: join(repositoryRoot, "package/src", name,
				platform === "linux" ? ".zig-cache" : DESKTOP_LOCAL_CACHE),
		})),
	];
}

function desktopRuntimeRoots(repositoryRoot, cacheRoot, initialize = false) {
	if (!cacheRoot || !isAbsolute(cacheRoot)) throw new Error("Desktop cache requires an absolute NSC_CACHE_PATH");
	const volume = realpathSync(cacheRoot);
	const workspace = realpathSync(repositoryRoot);
	return LOCAL_COMPILER_PROJECTS.map((name) => {
		const project = join(repositoryRoot, "package/src", name);
		const parent = join(project, ".zig-cache");
		const path = join(parent, "tmp");
		// Zig's std.testing.tmpDir uses this path even when a test specifies
		// a separate compiler cache. Runtime fixtures must have real ancestors.
		for (const entry of [project, parent, path]) {
			if (initialize && entry !== project && !existsSync(entry)) mkdirSync(entry);
			const stat = lstatSync(entry);
			if (stat.isSymbolicLink() || !stat.isDirectory()) throw new Error(`Desktop runtime fixture root must be an ordinary directory: ${entry}`);
			const actual = realpathSync(entry);
			const expected = join(workspace, relative(repositoryRoot, entry));
			if (relative(expected, actual) !== "") throw new Error(`Desktop runtime fixture root has a redirected ancestor: ${entry}`);
			const within = relative(volume, actual);
			if (!within || (within !== ".." && !within.startsWith(`..${sep}`) && !isAbsolute(within))) {
				throw new Error(`Desktop runtime fixture root must be outside NSC_CACHE_PATH: ${entry}`);
			}
		}
		return { name: `zig-${name}-tmp`, parent, path, resolvedPath: realpathSync(path) };
	});
}

export function initializeDesktopRuntimeRoots(repositoryRoot, cacheRoot) {
	return desktopRuntimeRoots(repositoryRoot, cacheRoot, true);
}

export function validateDesktopCacheRoots(paths, cacheRoot) {
	if (!cacheRoot || !isAbsolute(cacheRoot)) throw new Error("Desktop cache requires an absolute NSC_CACHE_PATH");
	const root = realpathSync(cacheRoot);
	if (!statSync(root).isDirectory()) throw new Error("NSC_CACHE_PATH must resolve to a directory");
	const resolved = paths.map(({ name, path }) => {
		if (!lstatSync(path).isSymbolicLink()) throw new Error(`Desktop cache root must be a Namespace symlink or junction: ${name}`);
		const resolvedPath = realpathSync(path);
		const within = relative(root, resolvedPath);
		if (!within || within === ".." || within.startsWith(`..${sep}`) || isAbsolute(within) || !statSync(resolvedPath).isDirectory()) {
			throw new Error(`Desktop cache root escapes NSC_CACHE_PATH: ${name}`);
		}
		return { name, path, resolvedPath };
	});
	for (const [index, left] of resolved.entries()) {
		for (const right of resolved.slice(index + 1)) {
			for (const [parent, child] of [[left, right], [right, left]]) {
				const between = relative(parent.resolvedPath, child.resolvedPath);
				if (!between || (between !== ".." && !between.startsWith(`..${sep}`) && !isAbsolute(between))) {
					throw new Error(`Desktop cache targets overlap: ${left.name} and ${right.name}`);
				}
			}
		}
	}
	return resolved;
}

function diskUsage(path, platform = "linux") {
	try {
		lstatSync(path);
		if (platform === "win32") {
			// Do not depend on Git Bash's du or traverse child junctions. Bound
			// enumeration so evidence collection cannot dominate a build.
			const deadline = performance.now() + 5000;
			const pending = [path];
			let bytes = 0;
			while (pending.length) {
				const directory = pending.pop();
				for (const entry of readdirSync(directory, { withFileTypes: true })) {
					if (performance.now() > deadline) return { bytes: null, error: "measurement-timeout" };
					const child = join(directory, entry.name);
					const stat = lstatSync(child);
					if (stat.isSymbolicLink()) continue;
					if (stat.isDirectory()) pending.push(child);
					else if (stat.isFile()) bytes += stat.size;
				}
			}
			return Number.isSafeInteger(bytes) ? { bytes } : { bytes: null, error: "unavailable" };
		}
		// Portable du reports allocated KiB; keep bytes numeric and the unit explicit.
		const output = execFileSync("du", ["-sk", path], {
			encoding: "utf8", timeout: 5000, maxBuffer: 16 * 1024,
			stdio: ["ignore", "pipe", "ignore"],
		});
		const match = output.match(/^\s*(\d+)\s/);
		const bytes = match ? Number(match[1]) * 1024 : NaN;
		return Number.isSafeInteger(bytes) ? { bytes } : { bytes: null, error: "unavailable" };
	} catch (error) {
		return error.code === "ENOENT" ? { bytes: 0, missing: true } : { bytes: null, error: "unavailable" };
	}
}

export function verifyDesktopZigCache(repositoryRoot, environment, paths, platform) {
	const binary = join(repositoryRoot, "package/vendors/zig", platform === "win32" ? "zig.exe" : "zig");
	const output = execFileSync(binary, ["env"], {
		encoding: "utf8", env: environment, timeout: 10_000, maxBuffer: 64 * 1024,
		stdio: ["ignore", "pipe", "ignore"],
	});
	// Zig 0.17 emits a Zig object; earlier releases emitted JSON. Keep the
	// evidence parser restricted to fields needed for cache selection.
	const value = output.trim().startsWith("{") ? JSON.parse(output) : {
		global_cache_dir: JSON.parse(output.match(/\.global_cache_dir\s*=\s*("(?:[^"\\]|\\.)*")/)?.[1] || "null"),
		version: JSON.parse(output.match(/\.version\s*=\s*("(?:[^"\\]|\\.)*")/)?.[1] || "null"),
		env: { ZIG_LOCAL_CACHE_DIR: JSON.parse(output.match(/\.ZIG_LOCAL_CACHE_DIR\s*=\s*("(?:[^"\\]|\\.)*")/)?.[1] || "null") },
	};
	const expected = paths.find(({ name }) => name === "zig-global");
	if (typeof value.global_cache_dir !== "string" || typeof value.version !== "string" ||
		realpathSync(value.global_cache_dir) !== expected.resolvedPath) {
		throw new Error("Vendored Zig did not select the mounted global compiler cache");
	}
	if (value.env?.ZIG_LOCAL_CACHE_DIR !== DESKTOP_LOCAL_CACHE || environment.ZIG_LOCAL_CACHE_DIR !== DESKTOP_LOCAL_CACHE) {
		throw new Error("Vendored Zig did not recognize the per-project compiler cache setting");
	}
	const localCaches = LOCAL_COMPILER_PROJECTS.map((project) => {
		const workingDirectory = join(repositoryRoot, "package/src", project);
		const configuredPath = resolve(workingDirectory, DESKTOP_LOCAL_CACHE);
		const mount = paths.find(({ name }) => name === `zig-${project}`);
		if (relative(mount.resolvedPath, realpathSync(configuredPath)) !== "") {
			throw new Error(`Vendored Zig local cache is not the expected mounted directory: ${project}`);
		}
		const populatedDirectories = ["h", "o", "z"].filter((name) => {
			try { return lstatSync(join(configuredPath, name)).isDirectory() && readdirSync(join(configuredPath, name)).length > 0; }
			catch { return false; }
		});
		if (populatedDirectories.length === 0) throw new Error(`Native compilation did not populate its mounted local cache: ${project}`);
		return { project, workingDirectory, configuredPath, resolvedPath: mount.resolvedPath, populatedDirectories };
	});
	return { binary, version: value.version, configuredPath: environment.ZIG_GLOBAL_CACHE_DIR,
		reportedPath: value.global_cache_dir, resolvedPath: expected.resolvedPath,
		localEnvironmentValue: value.env.ZIG_LOCAL_CACHE_DIR, localCaches };
}

export function runCacheCommand(command, {
	repositoryRoot = repository,
	environment = process.env,
	identity,
	homeDirectory = homedir(),
	verifyCompilerCache = false,
	log = console.log,
} = {}) {
	const started = performance.now();
	if (!["prepare", "record"].includes(command)) throw new Error("Usage: namespace-build-cache.mjs prepare|record");
	identity ??= collectSystemIdentity();
	const platform = identity.platform || "linux";
	const fingerprint = vendorFingerprint(repositoryRoot, identity);
	const current = provenanceFromEnvironment(environment);
	const vendors = join(repositoryRoot, "package/vendors");
	let paths = cachedPaths(repositoryRoot, homeDirectory, environment, platform);
	let runtimePaths;
	if (platform === "linux") {
		mkdirSync(vendors, { recursive: true });
		if (!lstatSync(vendors).isDirectory()) throw new Error("Vendor cache root must be a directory, not a symlink");
	} else {
		// Check every mount before invalidating any data. Desktop Namespace
		// hosts use links, unlike the established Linux bind mounts.
		paths = validateDesktopCacheRoots(paths, environment.NSC_CACHE_PATH);
		runtimePaths = desktopRuntimeRoots(repositoryRoot, environment.NSC_CACHE_PATH);
	}
	const metadataPath = join(vendors, METADATA_FILENAME);
	const metadata = readMetadata(metadataPath);
	const previousSuccess = metadata.value?.lastSuccess ?? null;
	const usage = paths.map(({ name, path, resolvedPath }) => ({ name, ...diskUsage(resolvedPath || path, platform) }));
	let status;
	let reason;
	let compilerCache;
	if (command === "prepare") {
		reason = metadata.reason || (metadata.value.status !== "complete" ? "incomplete-previous-job" :
			metadata.value.fingerprint !== fingerprint ? "fingerprint-changed" : "fingerprint-matched");
		status = reason === "fingerprint-matched" ? "reused" : "cold";
		if (status === "cold") {
			for (const entry of readdirSync(vendors)) rmSync(join(vendors, entry), { recursive: true, force: true });
		}
		if (platform === "win32") {
			// build.ts intentionally downloads the latest versions of these two
			// dependencies. Persisting their parent must not silently freeze them.
			for (const name of ["nuget", "webview2"]) rmSync(join(vendors, name), { recursive: true, force: true });
		}
		// Only record may bless a completed job; a failed preparation stays cold.
		writeMetadata(metadataPath, {
			schema: SCHEMA, status: "prepared", fingerprint, preparedBy: current,
			lastSuccess: status === "reused" ? previousSuccess : null,
		});
	} else {
		if (!metadata.value || metadata.value.status !== "prepared" ||
			metadata.value.fingerprint !== fingerprint ||
			JSON.stringify(metadata.value.preparedBy) !== JSON.stringify(current)) {
			throw new Error("Cannot record cache success without matching preparation for this job and fingerprint");
		}
		status = "recorded";
		reason = "successful-job";
		// The CLI enables this after the real build. Unit fixtures exercise the
		// metadata protocol without pretending to contain a compiler binary.
		if (platform !== "linux" && verifyCompilerCache) compilerCache = verifyDesktopZigCache(repositoryRoot, environment, paths, platform);
		writeMetadata(metadataPath, { ...metadata.value, status: "complete", lastSuccess: current });
	}
	const report = {
		schema: SCHEMA, command, status, reason, fingerprint, previousSuccess, current,
		// Zig caches use the compiler's own keys and survive vendor invalidation.
		cacheStateScope: "vendors",
		// A mounted directory can exist without compatible or complete contents.
		mountHit: ["true", "false"].includes(environment.ELECTROBUN_CACHE_MOUNT_HIT)
			? environment.ELECTROBUN_CACHE_MOUNT_HIT === "true" : null,
		arch: identity.arch,
		platform,
		...(compilerCache ? { compilerCache } : {}),
		toolVersions: platform === "linux"
			? { gcc: bounded(identity.gcc, 8192), gxx: bounded(identity.gxx, 8192), cmake: bounded(identity.cmake, 8192) }
			: Object.fromEntries(Object.entries(identity).map(([key, value]) => [key, bounded(value, 8192)])),
		...(platform === "linux" ? {} : { layout: DESKTOP_LAYOUT, mounts: paths, runtimePaths,
			refreshedVendorLeaves: platform === "win32" && command === "prepare" ? ["nuget", "webview2"] : [] }),
		diskUsage: { phase: command === "prepare" ? "before-prepare" : "after-build", unit: platform === "win32" ? "logical bytes (bounded enumeration)" : "allocated bytes (du -sk)", paths: usage },
		durationMs: Math.round(performance.now() - started),
	};
	log(JSON.stringify({ kind: "namespace-build-cache", ...report }));
	if (environment.RUNNER_TEMP) {
		const directory = join(environment.RUNNER_TEMP, "electrobun-namespace-cache");
		mkdirSync(directory, { recursive: true });
		writeFileSync(join(directory, `${command}.json`), `${JSON.stringify(report, null, 2)}\n`);
	}
	return report;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
	try {
		if (process.argv.length !== 3 || !["prepare", "record"].includes(process.argv[2])) {
			throw new Error("Usage: namespace-build-cache.mjs prepare|record");
		}
		runCacheCommand(process.argv[2], { verifyCompilerCache: true });
	} catch (error) {
		console.error(`Namespace build cache: ${error.message}`);
		process.exitCode = 1;
	}
}
