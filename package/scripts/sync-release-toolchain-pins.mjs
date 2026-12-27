#!/usr/bin/env node

import { randomUUID } from "node:crypto";
import {
	chmodSync,
	readFileSync,
	renameSync,
	rmSync,
	statSync,
	writeFileSync,
} from "node:fs";
import { basename, dirname, join, relative, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

import { parseStrictSemVer } from "../src/shared/strict-semver.js";
import { parseAppCottontailVersion, parseHutchPragma, resolvePairedCottontailVersion } from "./verify-release-toolchain.mjs";

const scriptPath = fileURLToPath(import.meta.url);
const defaultRepositoryRoot = dirname(dirname(dirname(scriptPath)));

function fail(message) {
	throw new Error(`Electrobun toolchain pin sync: ${message}`);
}

function assertExactVersion(value, label) {
	const parsed = parseStrictSemVer(value);
	if (!parsed) {
		fail(
			`${label} must be an exact SemVer 2.0.0 version, got ${JSON.stringify(value)}`,
		);
	}
	return value;
}

function replaceWorkflowField(source, name, value) {
	const candidates = [
		...source.matchAll(new RegExp(`^[\\t ]*${name}[\\t ]*:.*$`, "gm")),
	];
	if (candidates.length !== 1) {
		fail(
			`.github/workflows/release.yml must contain exactly one ${name} field; found ${candidates.length}`,
		);
	}

	const candidate = candidates[0];
	const exact = new RegExp(
		`^([\\t ]*${name}[\\t ]*:[\\t ]*)(["'])([^"'\\r\\n]+)\\2([\\t ]*)$`,
	).exec(candidate[0]);
	if (!exact) {
		fail(
			`.github/workflows/release.yml ${name} must be a single quoted scalar`,
		);
	}
	assertExactVersion(
		exact[3],
		`.github/workflows/release.yml ${name}`,
	);

	const replacement = `${exact[1]}${exact[2]}${value}${exact[2]}${exact[4]}`;
	return `${source.slice(0, candidate.index)}${replacement}${source.slice(
		candidate.index + candidate[0].length,
	)}`;
}

export function updateReleaseWorkflowPins(source, pins) {
	assertExactVersion(pins.hutch, "canonical Hutch pin");
	assertExactVersion(pins.cottontail, "canonical Cottontail pin");
	assertExactVersion(pins.appCottontail, "canonical app Cottontail pin");
	assertExactVersion(pins.pairedCottontail, "paired Cottontail pin");
	let updated = replaceWorkflowField(
		source,
		"EXPECTED_HUTCH_VERSION",
		pins.hutch,
	);
	updated = replaceWorkflowField(
		updated,
		"EXPECTED_COTTONTAIL_VERSION",
		pins.cottontail,
	);
	updated = replaceWorkflowField(
		updated,
		"EXPECTED_APP_COTTONTAIL_VERSION",
		pins.appCottontail,
	);
	updated = replaceWorkflowField(
		updated,
		"EXPECTED_PAIRED_COTTONTAIL_VERSION",
		pins.pairedCottontail,
	);
	return updated;
}

export function updateNpmResolverPin(source, hutchVersion) {
	assertExactVersion(hutchVersion, "canonical Hutch pin");
	const candidates = [
		...source.matchAll(
			/^[\t ]*const[\t ]+PAIRED_HUTCH_VERSION\b.*$/gm,
		),
	];
	if (candidates.length !== 1) {
		fail(
			`npm/electrobun/bin/resolve-hutch.cjs must contain exactly one PAIRED_HUTCH_VERSION constant; found ${candidates.length}`,
		);
	}

	const candidate = candidates[0];
	const exact = /^([\t ]*const[\t ]+PAIRED_HUTCH_VERSION[\t ]*=[\t ]*)(["'])([^"'\r\n]+)\2(;[\t ]*)$/.exec(
		candidate[0],
	);
	if (!exact) {
		fail(
			"npm/electrobun/bin/resolve-hutch.cjs PAIRED_HUTCH_VERSION must be a quoted const declaration ending in a semicolon",
		);
	}
	assertExactVersion(
		exact[3],
		"npm/electrobun/bin/resolve-hutch.cjs PAIRED_HUTCH_VERSION",
	);

	const replacement = `${exact[1]}${exact[2]}${hutchVersion}${exact[2]}${exact[4]}`;
	return `${source.slice(0, candidate.index)}${replacement}${source.slice(
		candidate.index + candidate[0].length,
	)}`;
}

export function updateProjectToolchainPins(source, pins, label) {
	assertExactVersion(pins.hutch, "canonical Hutch pin");
	assertExactVersion(pins.cottontail, "canonical Cottontail pin");
	parseHutchPragma(source, label);
	// Replace only the validated first line, preserving the project's body and
	// its original line endings, including CRLF checkouts on Windows.
	return source.replace(/^[^\r\n]*/, `// @hutch cli=${pins.hutch} cottontail=${pins.cottontail}`);
}

export function updateMigrationGuideHutchPin(source, hutchVersion) {
	assertExactVersion(hutchVersion, "canonical Hutch pin");
	const candidates = [...source.matchAll(/^\/\/ @hutch\b.*$/gm)];
	if (candidates.length !== 1) {
		fail(
			`docs/src/content/docs/electrobun/guides/migrating-to-v2.mdx must contain exactly one documented // @hutch pragma; found ${candidates.length}`,
		);
	}

	const candidate = candidates[0];
	const pins = parseHutchPragma(
		candidate[0],
		"docs/src/content/docs/electrobun/guides/migrating-to-v2.mdx documented pragma",
	);
	// Release validation may use prerelease toolchains while the public install
	// example continues to recommend the last stable Hutch release. Validate the
	// documented pragma above even when this sync leaves its contents unchanged.
	if (parseStrictSemVer(hutchVersion).prerelease !== null) return source;
	const replacement = `// @hutch cli=${hutchVersion} cottontail=${pins.cottontail}`;
	return `${source.slice(0, candidate.index)}${replacement}${source.slice(
		candidate.index + candidate[0].length,
	)}`;
}

function atomicWriteFile(path, source) {
	const mode = statSync(path).mode & 0o777;
	const temporaryPath = join(
		dirname(path),
		`.${basename(path)}.${process.pid}.${randomUUID()}.tmp`,
	);
	try {
		writeFileSync(temporaryPath, source, {
			encoding: "utf8",
			flag: "wx",
			mode,
		});
		chmodSync(temporaryPath, mode);
		renameSync(temporaryPath, path);
	} finally {
		rmSync(temporaryPath, { force: true });
	}
}

export function syncReleaseToolchainPins(repositoryRoot = defaultRepositoryRoot, {
	resolvePairedVersion = resolvePairedCottontailVersion,
} = {}) {
	const root = resolve(repositoryRoot);
	const configPath = join(root, "package", "hutch.config.ts");
	const workflowPath = join(root, ".github", "workflows", "release.yml");
	const resolverPath = join(
		root,
		"npm",
		"electrobun",
		"bin",
		"resolve-hutch.cjs",
	);
	const migrationGuidePath = join(
		root,
		"docs",
		"src",
		"content",
		"docs",
		"electrobun",
		"guides",
		"migrating-to-v2.mdx",
	);
	const pins = {
		...parseHutchPragma(readFileSync(configPath, "utf8"), "package/hutch.config.ts"),
		// This pin is maintained separately from the build pragma. Synchronizing
		// build tools must not silently change the runtime shipped in apps.
		appCottontail: parseAppCottontailVersion(readFileSync(
			join(root, "package", "src", "shared", "cottontail-version.ts"), "utf8",
		)),
	};
	// Ask the exact pinned Hutch release for its compiled pair. A project runtime
	// upgrade must never silently rewrite this independent provenance expectation.
	pins.pairedCottontail = assertExactVersion(
		resolvePairedVersion(pins.hutch, undefined, root), "paired Cottontail pin",
	);

	// Compute and validate every update before replacing any target. This
	// prevents a malformed later target from leaving an earlier one synchronized
	// only partially. Each changed file is then independently replaced with a
	// same-directory atomic rename.
	const updates = [
		{
			path: workflowPath,
			source: readFileSync(workflowPath, "utf8"),
			update: (source) => updateReleaseWorkflowPins(source, pins),
		},
		{
			path: resolverPath,
			source: readFileSync(resolverPath, "utf8"),
			update: (source) => updateNpmResolverPin(source, pins.hutch),
		},
		...["kitchen", "docs", ".github/actions/managed-compiler"].map((project) => {
			const path = join(root, project, "hutch.config.ts");
			return {
				path,
				source: readFileSync(path, "utf8"),
				update: (source) => updateProjectToolchainPins(source, pins, `${project}/hutch.config.ts`),
			};
		}),
		{
			path: migrationGuidePath,
			source: readFileSync(migrationGuidePath, "utf8"),
			update: (source) => updateMigrationGuideHutchPin(source, pins.hutch),
		},
	].map((entry) => ({ ...entry, updated: entry.update(entry.source) }));

	const changed = updates.filter(({ source, updated }) => source !== updated);
	for (const update of changed) atomicWriteFile(update.path, update.updated);

	return {
		pins,
		changed: changed.map(({ path }) =>
			relative(root, path).split("\\").join("/"),
		),
	};
}

const invokedPath = process.argv[1]
	? pathToFileURL(resolve(process.argv[1])).href
	: "";
if (invokedPath === import.meta.url) {
	try {
		const result = syncReleaseToolchainPins();
		const detail = result.changed.length
			? `updated ${result.changed.join(", ")}`
			: "already synchronized";
		console.log(
			`Hutch ${result.pins.hutch}, paired Cottontail ${result.pins.pairedCottontail}, build Cottontail ${result.pins.cottontail}, app Cottontail ${result.pins.appCottontail}: ${detail}.`,
		);
	} catch (error) {
		console.error(error instanceof Error ? error.message : error);
		process.exit(1);
	}
}
