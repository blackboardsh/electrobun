import assert from "node:assert/strict";
import {
	chmodSync,
	mkdirSync,
	mkdtempSync,
	readFileSync,
	readdirSync,
	rmSync,
	statSync,
	writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

import {
	syncReleaseToolchainPins as syncPins,
	updateMigrationGuideHutchPin,
	updateNpmResolverPin,
	updateProjectToolchainPins,
	updateReleaseWorkflowPins,
} from "./sync-release-toolchain-pins.mjs";

const projectNames = ["kitchen", "docs", "compiler"];
const oldPins = { hutch: "0.23.0", cottontail: "0.5.0", appCottontail: "0.4.0", pairedCottontail: "0.4.1" };
const newPins = { hutch: "0.24.0", cottontail: "0.6.0+release.1", appCottontail: "0.5.1", pairedCottontail: "0.5.0" };

function syncReleaseToolchainPins(root, pins = newPins) {
	return syncPins(root, { resolvePairedVersion(hutch, _run, cwd) {
		assert.equal(hutch, pins.hutch);
		assert.equal(cwd, root);
		return pins.pairedCottontail;
	} });
}

function workflow(pins = oldPins) {
	return `name: Release\r\n\r\njobs:\r\n  build:\r\n    env:\r\n      EXPECTED_HUTCH_VERSION: '${pins.hutch}'\r\n      EXPECTED_COTTONTAIL_VERSION: '${pins.cottontail}'\r\n      EXPECTED_APP_COTTONTAIL_VERSION: '${pins.appCottontail}'\r\n      EXPECTED_PAIRED_COTTONTAIL_VERSION: '${pins.pairedCottontail}'\r\n`;
}

function resolver(version = oldPins.hutch) {
	return `"use strict";\n\nconst PAIRED_HUTCH_VERSION = "${version}";\nconsole.log(PAIRED_HUTCH_VERSION);\n`;
}

function projectConfig(project, pins = oldPins) {
	return `// @hutch cli=${pins.hutch} cottontail=${pins.cottontail}\nexport default { name: "${project}" };\n`;
}

function migrationGuide(hutchVersion = oldPins.hutch) {
	return `# Migrating to v2\n\nFor an exact install:\n\n\`\`\`ts\n// @hutch cli=${hutchVersion} cottontail=0.5.0\nexport default {};\n\`\`\`\n`;
}

function createRepositoryFixture(t, options = {}) {
	const root = mkdtempSync(join(tmpdir(), "electrobun-pin-sync-"));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const packageDir = join(root, "package");
	const kitchenDir = join(root, "kitchen");
	const sharedDir = join(packageDir, "src", "shared");
	const compilerDir = join(root, ".github", "actions", "managed-compiler");
	const workflowDir = join(root, ".github", "workflows");
	const resolverDir = join(root, "npm", "electrobun", "bin");
	const migrationGuideDir = join(
		root,
		"docs",
		"src",
		"content",
		"docs",
		"electrobun",
		"guides",
	);
	for (const directory of [
		packageDir,
		kitchenDir,
		sharedDir,
		compilerDir,
		workflowDir,
		resolverDir,
		migrationGuideDir,
	]) {
		mkdirSync(directory, { recursive: true });
	}
	const paths = {
		config: join(packageDir, "hutch.config.ts"),
		appVersion: join(sharedDir, "cottontail-version.ts"),
		workflow: join(workflowDir, "release.yml"),
		resolver: join(resolverDir, "resolve-hutch.cjs"),
		compiler: join(compilerDir, "hutch.config.ts"),
		kitchen: join(kitchenDir, "hutch.config.ts"),
		docs: join(root, "docs", "hutch.config.ts"),
		migrationGuide: join(migrationGuideDir, "migrating-to-v2.mdx"),
	};
	writeFileSync(
		paths.config,
		options.config ??
			`// @hutch cli=${newPins.hutch} cottontail=${newPins.cottontail}\nexport default {};\n`,
	);
	writeFileSync(paths.workflow, options.workflow ?? workflow());
	writeFileSync(
		paths.appVersion,
		options.appVersion ?? `export const COTTONTAIL_VERSION = "${newPins.appCottontail}";\n`,
	);
	writeFileSync(paths.resolver, options.resolver ?? resolver());
	for (const project of projectNames) {
		writeFileSync(paths[project], options[project] ?? projectConfig(project));
	}
	writeFileSync(
		paths.migrationGuide,
		options.migrationGuide ?? migrationGuide(),
	);
	chmodSync(paths.workflow, 0o640);
	chmodSync(paths.resolver, 0o600);
	chmodSync(paths.migrationGuide, 0o644);
	return { root, paths };
}

test("pin synchronization is atomic per file and reaches a fixed point", (t) => {
	const fixture = createRepositoryFixture(t);
	const workflowMode = statSync(fixture.paths.workflow).mode & 0o777;
	const resolverMode = statSync(fixture.paths.resolver).mode & 0o777;
	const migrationGuideMode =
		statSync(fixture.paths.migrationGuide).mode & 0o777;

	const first = syncReleaseToolchainPins(fixture.root);
	assert.deepEqual(first, {
		pins: newPins,
		changed: [
			".github/workflows/release.yml",
			"npm/electrobun/bin/resolve-hutch.cjs",
			"kitchen/hutch.config.ts",
			"docs/hutch.config.ts",
			".github/actions/managed-compiler/hutch.config.ts",
			"docs/src/content/docs/electrobun/guides/migrating-to-v2.mdx",
		],
	});
	assert.equal(
		readFileSync(fixture.paths.workflow, "utf8"),
		workflow(newPins),
	);
	assert.equal(
		readFileSync(fixture.paths.resolver, "utf8"),
		resolver(newPins.hutch),
	);
	assert.equal(
		readFileSync(fixture.paths.migrationGuide, "utf8"),
		migrationGuide(newPins.hutch),
	);
	for (const project of projectNames) {
		assert.equal(readFileSync(fixture.paths[project], "utf8"), projectConfig(project, newPins));
	}
	assert.equal(statSync(fixture.paths.workflow).mode & 0o777, workflowMode);
	assert.equal(statSync(fixture.paths.resolver).mode & 0o777, resolverMode);
	assert.equal(
		statSync(fixture.paths.migrationGuide).mode & 0o777,
		migrationGuideMode,
	);
	assert.equal(
		readdirSync(join(fixture.root, ".github", "workflows")).some((name) =>
			name.endsWith(".tmp"),
		),
		false,
	);

	const second = syncReleaseToolchainPins(fixture.root);
	assert.deepEqual(second, { pins: newPins, changed: [] });
});

test("the managed compiler retains its independently pinned seed devkit", (t) => {
	const fixture = createRepositoryFixture(t);
	const seed = 'export default { electrobun: { version: "2.0.9-beta.47" } };';
	writeFileSync(fixture.paths.compiler, `// @hutch cli=${oldPins.hutch} cottontail=${oldPins.cottontail}\n${seed}`);
	syncReleaseToolchainPins(fixture.root);
	assert.equal(readFileSync(fixture.paths.compiler, "utf8"),
		`// @hutch cli=${newPins.hutch} cottontail=${newPins.cottontail}\n${seed}`);
});

test("build pin synchronization preserves the independent app runtime pin", (t) => {
	const fixture = createRepositoryFixture(t);
	const appSource = readFileSync(fixture.paths.appVersion, "utf8");
	const configSource = readFileSync(fixture.paths.config, "utf8");
	assert.notEqual(newPins.cottontail, newPins.appCottontail);
	assert.deepEqual(syncReleaseToolchainPins(fixture.root).pins, newPins);
	assert.equal(readFileSync(fixture.paths.workflow, "utf8"), workflow(newPins));
	assert.equal(readFileSync(fixture.paths.appVersion, "utf8"), appSource);
	assert.equal(readFileSync(fixture.paths.config, "utf8"), configSource);
	assert.deepEqual(syncReleaseToolchainPins(fixture.root), { pins: newPins, changed: [] });
});

test("prerelease pins preserve the documented stable install until a stable pin is selected", (t) => {
	const prereleasePins = { ...newPins, hutch: "0.28.2-canary.0" };
	const fixture = createRepositoryFixture(t, {
		config: `// @hutch cli=${prereleasePins.hutch} cottontail=${prereleasePins.cottontail}\n`,
	});
	const documentedInstall = readFileSync(fixture.paths.migrationGuide, "utf8");
	assert.deepEqual(syncReleaseToolchainPins(fixture.root, prereleasePins), {
		pins: prereleasePins,
		changed: [
			".github/workflows/release.yml",
			"npm/electrobun/bin/resolve-hutch.cjs",
			"kitchen/hutch.config.ts",
			"docs/hutch.config.ts",
			".github/actions/managed-compiler/hutch.config.ts",
		],
	});
	assert.equal(readFileSync(fixture.paths.workflow, "utf8"), workflow(prereleasePins));
	assert.equal(readFileSync(fixture.paths.resolver, "utf8"), resolver(prereleasePins.hutch));
	for (const project of projectNames) {
		assert.equal(readFileSync(fixture.paths[project], "utf8"), projectConfig(project, prereleasePins));
	}
	assert.equal(readFileSync(fixture.paths.migrationGuide, "utf8"), documentedInstall);
	assert.deepEqual(syncReleaseToolchainPins(fixture.root, prereleasePins), {
		pins: prereleasePins,
		changed: [],
	});

	const stablePins = { ...prereleasePins, hutch: "0.28.2+intel-ci.1" };
	writeFileSync(fixture.paths.config,
		`// @hutch cli=${stablePins.hutch} cottontail=${stablePins.cottontail}\n`);
	assert.deepEqual(syncReleaseToolchainPins(fixture.root, stablePins), {
		pins: stablePins,
		changed: [
			".github/workflows/release.yml",
			"npm/electrobun/bin/resolve-hutch.cjs",
			"kitchen/hutch.config.ts",
			"docs/hutch.config.ts",
			".github/actions/managed-compiler/hutch.config.ts",
			"docs/src/content/docs/electrobun/guides/migrating-to-v2.mdx",
		],
	});
	assert.equal(readFileSync(fixture.paths.workflow, "utf8"), workflow(stablePins));
	assert.equal(readFileSync(fixture.paths.resolver, "utf8"), resolver(stablePins.hutch));
	assert.equal(readFileSync(fixture.paths.migrationGuide, "utf8"), migrationGuide(stablePins.hutch));
	assert.deepEqual(syncReleaseToolchainPins(fixture.root, stablePins), {
		pins: stablePins,
		changed: [],
	});
});

test("project Cottontail upgrades preserve Hutch's independently discovered compiled pair", (t) => {
	const pins = { hutch: "0.28.0-canary.8", cottontail: "0.7.2-canary.7", appCottontail: "0.7.2-canary.7", pairedCottontail: "0.7.2-canary.6" };
	const fixture = createRepositoryFixture(t, {
		config: `// @hutch cli=${pins.hutch} cottontail=${pins.cottontail}\n`,
		appVersion: `export const COTTONTAIL_VERSION = "${pins.appCottontail}";\n`,
	});
	const result = syncPins(fixture.root, { resolvePairedVersion(hutch) {
		assert.equal(hutch, pins.hutch);
		return pins.pairedCottontail;
	} });
	assert.deepEqual(result.pins, pins);
	assert.equal(readFileSync(fixture.paths.workflow, "utf8"), workflow(pins));
});

test("a missing or non-exact compiled pair prevents every target mutation", (t) => {
	for (const paired of [undefined, "canary", "^0.7.2"]) {
		const fixture = createRepositoryFixture(t);
		assert.throws(() => syncPins(fixture.root, { resolvePairedVersion: () => paired }), /paired Cottontail pin must be an exact SemVer/);
		assert.equal(readFileSync(fixture.paths.workflow, "utf8"), workflow());
		assert.equal(readFileSync(fixture.paths.resolver, "utf8"), resolver());
		assert.equal(readFileSync(fixture.paths.migrationGuide, "utf8"), migrationGuide());
	}
});

test("a malformed canonical app pin prevents every target mutation", (t) => {
	const fixture = createRepositoryFixture(t, {
		appVersion: 'export const COTTONTAIL_VERSION = "canary";\n',
	});
	assert.throws(() => syncReleaseToolchainPins(fixture.root), /app Cottontail pin must be an exact SemVer/);
	assert.equal(readFileSync(fixture.paths.workflow, "utf8"), workflow());
	assert.equal(readFileSync(fixture.paths.resolver, "utf8"), resolver());
	assert.equal(readFileSync(fixture.paths.migrationGuide, "utf8"), migrationGuide());
});

test("pin synchronization validates every target before mutating any", (t) => {
	const originalWorkflow = workflow();
	const fixture = createRepositoryFixture(t, {
		workflow: originalWorkflow,
		resolver: resolver("latest"),
	});
	assert.throws(
		() => syncReleaseToolchainPins(fixture.root),
		/PAIRED_HUTCH_VERSION must be an exact SemVer 2\.0\.0/,
	);
	assert.equal(readFileSync(fixture.paths.workflow, "utf8"), originalWorkflow);
	assert.equal(readFileSync(fixture.paths.resolver, "utf8"), resolver("latest"));
});

test("project pin synchronization preserves file contents, modes, and Windows line endings", (t) => {
	const suffix = '\r\n// Project-specific settings: café\r\nexport default { scripts: { build: "hutch build.ts" } };\r\n';
	const source = `// @hutch cli=${oldPins.hutch} cottontail=${oldPins.cottontail}${suffix}`;
	const fixture = createRepositoryFixture(t, { kitchen: source, docs: source, compiler: source });
	chmodSync(fixture.paths.kitchen, 0o640);
	chmodSync(fixture.paths.docs, 0o600);
	const modes = projectNames.map((project) => statSync(fixture.paths[project]).mode & 0o777);
	syncReleaseToolchainPins(fixture.root);
	for (const [index, project] of projectNames.entries()) {
		assert.equal(readFileSync(fixture.paths[project], "utf8"),
			`// @hutch cli=${newPins.hutch} cottontail=${newPins.cottontail}${suffix}`);
		assert.equal(statSync(fixture.paths[project]).mode & 0o777, modes[index]);
	}
});

test("malformed project pragmas prevent every pin mutation", (t) => {
	for (const project of projectNames) {
		const fixture = createRepositoryFixture(t, { [project]: projectConfig(project, { ...oldPins, hutch: "latest" }) });
		const originals = Object.entries(fixture.paths).map(([name, path]) => [name, readFileSync(path, "utf8")]);
		assert.throws(() => syncReleaseToolchainPins(fixture.root), /Hutch pin must be an exact SemVer/);
		for (const [name, source] of originals) assert.equal(readFileSync(fixture.paths[name], "utf8"), source);
	}
	assert.throws(() => updateProjectToolchainPins("export default {};\n", newPins, "docs/hutch.config.ts"),
		/docs\/hutch.config.ts must start with an exact/);
});

for (const hutch of [newPins.hutch, "0.28.2-canary.0"]) {
	test(`a malformed documented pin prevents every target mutation for Hutch ${hutch}`, (t) => {
		const pins = { ...newPins, hutch };
		const originalWorkflow = workflow();
		const originalResolver = resolver();
		const fixture = createRepositoryFixture(t, {
			config: `// @hutch cli=${pins.hutch} cottontail=${pins.cottontail}\n`,
			workflow: originalWorkflow,
			resolver: originalResolver,
			migrationGuide: migrationGuide("latest"),
		});
		assert.throws(
			() => syncReleaseToolchainPins(fixture.root, pins),
			/documented pragma Hutch pin must be an exact SemVer 2\.0\.0/,
		);
		assert.equal(readFileSync(fixture.paths.workflow, "utf8"), originalWorkflow);
		assert.equal(readFileSync(fixture.paths.resolver, "utf8"), originalResolver);
		assert.equal(
			readFileSync(fixture.paths.migrationGuide, "utf8"),
			migrationGuide("latest"),
		);
	});
}

test("pin synchronization rejects malformed canonical pragma pins", (t) => {
	const fixture = createRepositoryFixture(t, {
		config:
			"// @hutch cli=^0.24.0 cottontail=0.6.0\nexport default {};\n",
	});
	assert.throws(
		() => syncReleaseToolchainPins(fixture.root),
		/package\/hutch\.config\.ts Hutch pin must be an exact SemVer 2\.0\.0/,
	);
});

test("workflow synchronization rejects missing, duplicate, and malformed fields", () => {
	assert.throws(
		() => updateReleaseWorkflowPins(workflow().replace(/^.*EXPECTED_PAIRED_COTTONTAIL_VERSION[^\n]*\n/m, ""), newPins),
		/exactly one EXPECTED_PAIRED_COTTONTAIL_VERSION field; found 0/,
	);
	assert.throws(
		() => updateReleaseWorkflowPins(`${workflow()}      EXPECTED_PAIRED_COTTONTAIL_VERSION: '0.4.0'\n`, newPins),
		/exactly one EXPECTED_PAIRED_COTTONTAIL_VERSION field; found 2/,
	);
	assert.throws(
		() => updateReleaseWorkflowPins(workflow().replace(/^.*EXPECTED_APP_COTTONTAIL_VERSION[^\n]*\n/m, ""), newPins),
		/exactly one EXPECTED_APP_COTTONTAIL_VERSION field; found 0/,
	);
	assert.throws(
		() => updateReleaseWorkflowPins(`${workflow()}      EXPECTED_APP_COTTONTAIL_VERSION: '0.4.0'\n`, newPins),
		/exactly one EXPECTED_APP_COTTONTAIL_VERSION field; found 2/,
	);
	assert.throws(
		() =>
			updateReleaseWorkflowPins(
				"env:\n  EXPECTED_HUTCH_VERSION: '0.23.0'\n",
				newPins,
			),
		/exactly one EXPECTED_COTTONTAIL_VERSION field; found 0/,
	);
	assert.throws(
		() =>
			updateReleaseWorkflowPins(
				`${workflow()}      EXPECTED_HUTCH_VERSION: '0.22.0'\n`,
				newPins,
			),
		/exactly one EXPECTED_HUTCH_VERSION field; found 2/,
	);
	assert.throws(
		() =>
			updateReleaseWorkflowPins(
				workflow().replace("'0.23.0'", "latest"),
				newPins,
			),
		/must be a single quoted scalar/,
	);
	assert.throws(
		() =>
			updateReleaseWorkflowPins(
				workflow().replace("0.23.0", "production"),
				newPins,
			),
		/EXPECTED_HUTCH_VERSION must be an exact SemVer 2\.0\.0/,
	);
});

test("resolver synchronization rejects missing, duplicate, and malformed constants", () => {
	assert.throws(
		() => updateNpmResolverPin("module.exports = {};\n", newPins.hutch),
		/exactly one PAIRED_HUTCH_VERSION constant; found 0/,
	);
	assert.throws(
		() =>
			updateNpmResolverPin(
				`${resolver()}const PAIRED_HUTCH_VERSION = "0.22.0";\n`,
				newPins.hutch,
			),
		/exactly one PAIRED_HUTCH_VERSION constant; found 2/,
	);
	assert.throws(
		() =>
			updateNpmResolverPin(
				"const PAIRED_HUTCH_VERSION = latest;\n",
				newPins.hutch,
			),
		/must be a quoted const declaration/,
	);
	assert.throws(
		() => updateNpmResolverPin(resolver("latest"), newPins.hutch),
		/PAIRED_HUTCH_VERSION must be an exact SemVer 2\.0\.0/,
	);
});

for (const hutch of [newPins.hutch, "0.28.2-canary.0"]) {
	test(`migration-guide synchronization rejects missing, duplicate, and malformed pins for Hutch ${hutch}`, () => {
		assert.throws(
			() => updateMigrationGuideHutchPin("# No install example\n", hutch),
			/exactly one documented \/\/ @hutch pragma; found 0/,
		);
		assert.throws(
			() =>
				updateMigrationGuideHutchPin(
					`${migrationGuide()}\n// @hutch cli=0.22.0 cottontail=0.5.0\n`,
					hutch,
				),
			/exactly one documented \/\/ @hutch pragma; found 2/,
		);
		assert.throws(
			() => updateMigrationGuideHutchPin(migrationGuide("latest"), hutch),
			/documented pragma Hutch pin must be an exact SemVer 2\.0\.0/,
		);
		assert.throws(
			() =>
				updateMigrationGuideHutchPin(
					migrationGuide().replace("cottontail=0.5.0", "cottontail=production"),
					hutch,
				),
			/documented pragma Cottontail pin must be an exact SemVer 2\.0\.0/,
		);
	});
}
