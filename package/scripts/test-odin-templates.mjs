#!/usr/bin/env node

import { spawnSync } from "node:child_process";
import { odinTemplateSdk } from "./odin-template-sdk.mjs";
import {
	existsSync,
	mkdtempSync,
	readdirSync,
	rmSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const packageRoot = dirname(dirname(fileURLToPath(import.meta.url)));
const repositoryRoot = resolve(packageRoot, "..");
const templatesRoot = join(repositoryRoot, "templates");
// The vendored Odin toolchain has no Windows ARM64 target, matching the
// supported Kitchen matrix and package dependency installation.
if (process.platform === "win32" && process.arch === "arm64") {
	console.log("Odin Kitchen check and template tests skipped: Windows ARM64 is unsupported.");
	process.exit(0);
}
const odinBinary = join(
	packageRoot,
	"vendors",
	"odin",
	process.platform === "win32" ? "odin.exe" : "odin",
);

if (!existsSync(odinBinary)) {
	throw new Error(
		`Vendored Odin compiler not found at ${odinBinary}. Run the package setup/build first.`,
	);
}

function templateTestPackages() {
	return readdirSync(templatesRoot, { withFileTypes: true })
		.filter((entry) => entry.isDirectory() && entry.name.startsWith("odin-"))
		.map((entry) => ({
			name: entry.name,
			source: join(templatesRoot, entry.name, "src", "odin"),
		}))
		.filter(
			(template) =>
				existsSync(template.source) &&
				readdirSync(template.source).some((file) => file.endsWith("_test.odin")),
		)
		.sort((left, right) => left.name.localeCompare(right.name));
}

function removeTemporaryDirectory(path) {
	try {
		rmSync(path, {
			recursive: true,
			force: true,
			maxRetries: 40,
			retryDelay: 250,
		});
	} catch (error) {
		// Windows scanners can retain the generated test executable after Odin
		// exits. It lives under the OS temp directory, never in the worktree.
		if (process.platform === "win32" && error?.code === "EPERM") return;
		throw error;
	}
}

const tests = templateTestPackages();
if (tests.length === 0) {
	throw new Error("No Odin template test packages were found");
}

const executionRoot = mkdtempSync(join(tmpdir(), "electrobun-odin-run-"));
try {
	const collection = odinTemplateSdk(packageRoot, executionRoot, process.env.GITHUB_ACTIONS === "true");
	console.log("Checking Kitchen against the Odin SDK at", collection);
	const kitchenCheck = spawnSync(
		odinBinary,
		[
			"check",
			join(repositoryRoot, "kitchen", "src", "odin"),
			"-no-entry-point",
			`-collection:electrobun_sdk=${collection}`,
		],
		{ cwd: executionRoot, stdio: "inherit" },
	);
	if (kitchenCheck.error) throw kitchenCheck.error;
	if (kitchenCheck.status !== 0) {
		throw new Error(
			`Kitchen Odin check failed with exit code ${kitchenCheck.status ?? "unknown"}`,
		);
	}

	for (const test of tests) {
		console.log(`Testing ${test.name}...`);
		const result = spawnSync(
			odinBinary,
			[
				"test",
				test.source,
				`-collection:electrobun_sdk=${collection}`,
			],
			{ cwd: executionRoot, stdio: "inherit" },
		);
		if (result.error) throw result.error;
		if (result.status !== 0) {
			throw new Error(
				`${test.name} Odin tests failed with exit code ${result.status ?? "unknown"}`,
			);
		}
	}
} finally {
	removeTemporaryDirectory(executionRoot);
}

console.log(`Odin Kitchen check and template tests passed (${tests.length} template packages).`);
