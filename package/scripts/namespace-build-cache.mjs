#!/usr/bin/env node
// Namespace mounts vendors itself; invalidation must only remove its children.
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { lstatSync, mkdirSync, readFileSync, readdirSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

export const VENDOR_INPUTS = [
	"package/build.ts",
	"package/src/shared/build-dependencies.ts",
	"package/src/shared/cef-version.ts",
	"package/src/shared/rust-version.ts",
	"package/src/shared/go-version.ts",
	"package/src/shared/odin-version.ts",
];
export const METADATA_FILENAME = ".electrobun-ci-cache.json";
const SCHEMA = 1;
const repository = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const sha256 = (value) => createHash("sha256").update(value).digest("hex");
const bounded = (value, length) => typeof value === "string" ? value.slice(0, length) : "";

function toolVersion(tool) {
	return execFileSync(tool, ["--version"], {
		encoding: "utf8", timeout: 10_000, maxBuffer: 64 * 1024,
		stdio: ["ignore", "pipe", "ignore"],
	}).trim();
}

export function collectSystemIdentity() {
	if (process.platform !== "linux") throw new Error("Namespace build caching requires Linux");
	return {
		arch: process.arch,
		osRelease: readFileSync("/etc/os-release", "utf8"),
		gcc: toolVersion("gcc"),
		gxx: toolVersion("g++"),
		cmake: toolVersion("cmake"),
	};
}

export function vendorFingerprint(repositoryRoot, identity) {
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

export function cachedPaths(repositoryRoot, homeDirectory = homedir(), environment = process.env) {
	return [
		{ name: "vendors", path: join(repositoryRoot, "package/vendors") },
		{ name: "zig-global", path: join(environment.XDG_CACHE_HOME || join(homeDirectory, ".cache"), "zig") },
		...["core", "ui-core", "launcher", "extractor"].map((name) => ({
			name: `zig-${name}`, path: join(repositoryRoot, "package/src", name, ".zig-cache"),
		})),
	];
}

function diskUsage(path) {
	try {
		lstatSync(path);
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

export function runCacheCommand(command, {
	repositoryRoot = repository,
	environment = process.env,
	identity = collectSystemIdentity(),
	homeDirectory = homedir(),
	log = console.log,
} = {}) {
	if (!["prepare", "record"].includes(command)) throw new Error("Usage: namespace-build-cache.mjs prepare|record");
	const fingerprint = vendorFingerprint(repositoryRoot, identity);
	const current = provenanceFromEnvironment(environment);
	const vendors = join(repositoryRoot, "package/vendors");
	mkdirSync(vendors, { recursive: true });
	if (!lstatSync(vendors).isDirectory()) throw new Error("Vendor cache root must be a directory, not a symlink");
	const metadataPath = join(vendors, METADATA_FILENAME);
	const metadata = readMetadata(metadataPath);
	const previousSuccess = metadata.value?.lastSuccess ?? null;
	const usage = cachedPaths(repositoryRoot, homeDirectory, environment).map(({ name, path }) => ({ name, ...diskUsage(path) }));
	let status;
	let reason;
	if (command === "prepare") {
		reason = metadata.reason || (metadata.value.status !== "complete" ? "incomplete-previous-job" :
			metadata.value.fingerprint !== fingerprint ? "fingerprint-changed" : "fingerprint-matched");
		status = reason === "fingerprint-matched" ? "reused" : "cold";
		if (status === "cold") {
			for (const entry of readdirSync(vendors)) rmSync(join(vendors, entry), { recursive: true, force: true });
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
		toolVersions: { gcc: bounded(identity.gcc, 8192), gxx: bounded(identity.gxx, 8192), cmake: bounded(identity.cmake, 8192) },
		diskUsage: { phase: command === "prepare" ? "before-prepare" : "after-build", unit: "allocated bytes (du -sk)", paths: usage },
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
		runCacheCommand(process.argv[2]);
	} catch (error) {
		console.error(`Namespace build cache: ${error.message}`);
		process.exitCode = 1;
	}
}
