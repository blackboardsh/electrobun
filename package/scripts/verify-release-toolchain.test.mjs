import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";

import {
	verifyAppBunVersion,
	parseAppCottontailVersion,
	parseHutchPragma,
	resolvePinnedHutchExecutable,
	resolvePairedCottontailVersion,
	runReleaseToolchainCli,
	verifyAppCottontailVersion,
	verifyReleaseToolchain,
} from "./verify-release-toolchain.mjs";

test("app runtime provenance accepts an independent exact source pin", () => {
	const build = parseHutchPragma("// @hutch cli=0.27.0-canary.6 cottontail=0.7.0-canary.7\n");
	const source = '// App runtime component, independent of build tools.\r\nexport const COTTONTAIL_VERSION = "0.7.0-canary.6";\r\n';
	const app = parseAppCottontailVersion(source);
	assert.notEqual(app, build.cottontail);
	assert.equal(verifyAppCottontailVersion({
		source,
		manifest: { toolchains: { cottontail: { defaultVersion: app } } },
		expectedVersion: app,
	}), app);
});

test("app runtime provenance rejects stale source and emitted pins independently", () => {
	const expectedVersion = "0.7.0-canary.7";
	const source = `export const COTTONTAIL_VERSION = "${expectedVersion}";\n`;
	const manifest = { toolchains: { cottontail: { defaultVersion: expectedVersion } } };
	assert.throws(() => verifyAppCottontailVersion({
		source: source.replace("canary.7", "canary.6"), manifest, expectedVersion,
	}), /source app Cottontail pin: expected "0\.7\.0-canary\.7", got "0\.7\.0-canary\.6"/);
	assert.throws(() => verifyAppCottontailVersion({
		source,
		manifest: { toolchains: { cottontail: { defaultVersion: "0.7.0-canary.6" } } },
		expectedVersion,
	}), /emitted app Cottontail pin: expected "0\.7\.0-canary\.7", got "0\.7\.0-canary\.6"/);
	assert.throws(() => verifyAppCottontailVersion({ source, manifest: {}, expectedVersion }),
		/emitted app Cottontail pin must be an exact SemVer/);
});

test("app runtime source parsing rejects missing, duplicate, and non-exact constants", () => {
	for (const source of ["", 'const COTTONTAIL_VERSION = "0.7.0";\n']) {
		assert.throws(() => parseAppCottontailVersion(source), /exactly one exported COTTONTAIL_VERSION constant; found 0/);
	}
	assert.throws(() => parseAppCottontailVersion('export const COTTONTAIL_VERSION = "0.7.0";\n'.repeat(2)),
		/exactly one exported COTTONTAIL_VERSION constant; found 2/);
	assert.throws(() => parseAppCottontailVersion('export const COTTONTAIL_VERSION = otherPin;\n'), /quoted const declaration/);
	for (const version of ["canary", "^0.7.0", "0.7.0-canary.01"]) {
		assert.throws(() => parseAppCottontailVersion(`export const COTTONTAIL_VERSION = "${version}";\n`), /app Cottontail pin must be an exact SemVer/);
	}
});

test("release provenance requires a separate exact app expectation before probing", () => {
	for (const version of [undefined, "canary", "^0.7.0", "0.7.0-canary.01"]) {
		assert.throws(() => verifyReleaseToolchain({
			EXPECTED_HUTCH_VERSION: "0.27.0-canary.6",
			EXPECTED_COTTONTAIL_VERSION: "0.7.0-canary.7",
			EXPECTED_APP_COTTONTAIL_VERSION: version,
		}), /EXPECTED_APP_COTTONTAIL_VERSION must be an exact SemVer/);
	}
});

test("release provenance accepts only the exact Hutch pragma format", () => {
	assert.deepEqual(
		parseHutchPragma("// @hutch cli=0.5.0 cottontail=0.3.0\nexport default {};\n"),
		{ hutch: "0.5.0", cottontail: "0.3.0" },
	);
	assert.throws(
		() => parseHutchPragma("// @dash cli=0.5.0 cottontail=0.3.0\n"),
		/must start with an exact \/\/ @hutch/,
	);
	assert.throws(
		() => parseHutchPragma("// @hutch cottontail=0.3.0 cli=0.5.0\n"),
		/must start with an exact \/\/ @hutch/,
	);
});

test("release provenance accepts exact stable and prerelease SemVer", () => {
	assert.deepEqual(
		parseHutchPragma(
			"// @hutch cli=0.5.0+release.01 cottontail=0.3.0+macos-arm64\n",
		),
		{
			hutch: "0.5.0+release.01",
			cottontail: "0.3.0+macos-arm64",
		},
	);
	assert.deepEqual(
		parseHutchPragma(
			"// @hutch cli=0.26.0-canary.1 cottontail=0.6.0-canary.5\n",
		),
		{
			hutch: "0.26.0-canary.1",
			cottontail: "0.6.0-canary.5",
		},
	);
});

test("release provenance rejects non-exact Hutch pragma pins", () => {
	for (const version of [
		"0.5.0-beta.01",
		"^0.5.0",
		"latest",
		"file:../hutch",
		"../hutch",
		"v0.5.0",
		"00.5.0",
	]) {
		assert.throws(
			() =>
				parseHutchPragma(
					`// @hutch cli=${version} cottontail=0.3.0\n`,
				),
			/exact SemVer 2\.0\.0/,
			`expected Hutch pin ${JSON.stringify(version)} to be rejected`,
		);
		assert.throws(
			() =>
				parseHutchPragma(
					`// @hutch cli=0.5.0 cottontail=${version}\n`,
				),
			/exact SemVer 2\.0\.0/,
			`expected Cottontail pin ${JSON.stringify(version)} to be rejected`,
		);
	}
});

test("release provenance rejects invalid expected production versions before probing", () => {
	for (const version of [
		"0.5.0-01",
		"~0.5.0",
		"production",
		"file:../hutch",
		"0.5",
	]) {
		assert.throws(
			() =>
				verifyReleaseToolchain({
					EXPECTED_HUTCH_VERSION: version,
					EXPECTED_COTTONTAIL_VERSION: "0.3.0",
				}),
			/EXPECTED_HUTCH_VERSION must be an exact SemVer 2\.0\.0/,
		);
		assert.throws(
			() =>
				verifyReleaseToolchain({
					EXPECTED_HUTCH_VERSION: "0.5.0",
					EXPECTED_COTTONTAIL_VERSION: version,
				}),
			/EXPECTED_COTTONTAIL_VERSION must be an exact SemVer 2\.0\.0/,
		);
	}
});

test("pin:latest bootstraps through the old self-update verb before repinning", () => {
	const config = readFileSync(
		new URL("../hutch.config.ts", import.meta.url),
		"utf8",
	);
	// This task is initially interpreted by the repository's old pinned engine.
	// Keep its first verb compatible with Hutch releases that predate the
	// user-facing `hutch upgrade` alias.
	assert.match(
		config,
		/"pin:latest":\s*"hutch self update && cd \.\. && hutch self pin --recursive && hutch cottontail pin --recursive && node package\/scripts\/sync-release-toolchain-pins\.mjs"/,
	);
	assert.doesNotMatch(config, /"pin:latest":\s*"hutch upgrade\b/);
	assert.doesNotMatch(config, /\bhutch cottontail update\b/);
	assert.match(config, /"test:version-bump":\s*"[^"\n]*scripts\/verify-release-toolchain\.test\.mjs/,
		"the normal release checks must exercise provenance regressions before shipping");
});

test("release provenance resolves the exact pin when the channel has advanced", () => {
	const pinned = "0.28.0-canary.3";
	const latest = "0.28.0-canary.4";
	const executable = realpathSync(process.execPath);
	const calls = [];
	const run = (command, args) => {
		calls.push([command, args]);
		if (command === "hutch" && args[0] === "self" && args[1] === "path") {
			assert.equal(args[2], pinned, `must not select the channel now at ${latest}`);
			return executable;
		}
		assert.equal(command, executable);
		assert.deepEqual(args, ["--version"]);
		return pinned;
	};
	assert.equal(resolvePinnedHutchExecutable(pinned, run), executable);
	assert.equal(calls.length, 2);
});

test("release provenance rejects a resolved executable with the wrong version", () => {
	assert.throws(() => resolvePinnedHutchExecutable("0.28.0-canary.3", (command) =>
		command === "hutch" ? process.execPath : "0.28.0-canary.4"),
	/Hutch executable: expected "0\.28\.0-canary\.3", got "0\.28\.0-canary\.4"/);
});

test("compiled pair discovery uses the version-verified exact Hutch engine", () => {
	const executable = realpathSync(process.execPath);
	const calls = [];
	assert.equal(resolvePairedCottontailVersion("0.28.0-canary.8", (command, args) => {
		calls.push([command, args]);
		if (command === "hutch") {
			assert.deepEqual(args, ["self", "path", "0.28.0-canary.8"]);
			return executable;
		}
		assert.equal(command, executable);
		if (args[0] === "--version") return "0.28.0-canary.8";
		assert.deepEqual(args, ["cottontail", "version"]);
		return "0.7.2-canary.6";
	}), "0.7.2-canary.6");
	assert.equal(calls.length, 3);
	assert.throws(() => resolvePairedCottontailVersion("0.28.0-canary.8", (command) =>
		command === "hutch" ? executable : "0.28.0-canary.9"), /Hutch executable: expected/);
});

function createProvenanceFixture(t, options = {}) {
	const root = mkdtempSync(join(tmpdir(), "electrobun-provenance-"));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const environment = {
		EXPECTED_HUTCH_VERSION: options.hutchVersion ?? "0.28.0-canary.9",
		EXPECTED_PAIRED_COTTONTAIL_VERSION: options.expectedPairedVersion ?? "0.7.2-canary.7",
		EXPECTED_COTTONTAIL_VERSION: "0.7.2-canary.7",
		EXPECTED_APP_COTTONTAIL_VERSION: options.appVersion ?? "0.7.2-canary.7",
	};
	function write(path, contents) {
		mkdirSync(dirname(path), { recursive: true });
		writeFileSync(path, contents);
	}
	for (const project of ["package", "kitchen", "docs"]) {
		write(join(root, project, "hutch.config.ts"), `// @hutch cli=${environment.EXPECTED_HUTCH_VERSION} cottontail=${environment.EXPECTED_COTTONTAIL_VERSION}\n`);
	}
	write(join(root, "package", "src", "shared", "cottontail-version.ts"), `export const COTTONTAIL_VERSION = "${environment.EXPECTED_APP_COTTONTAIL_VERSION}";\n`);
	write(join(root, "package", "src", "shared", "bun-version.ts"), 'export const BUN_VERSION = "1.4.0";\n');
	write(join(root, "package", "dist", "native-devkit.json"), JSON.stringify({ toolchains: {
		bun: { defaultVersion: "1.4.0" }, cottontail: { defaultVersion: environment.EXPECTED_APP_COTTONTAIL_VERSION },
	} }));
	const executables = {};
	for (const [product, version] of [["hutch", environment.EXPECTED_HUTCH_VERSION], ["cottontail", environment.EXPECTED_PAIRED_COTTONTAIL_VERSION]]) {
		const releaseRoot = join(root, "releases", product);
		const executable = join(releaseRoot, "bin", `${product}.exe`);
		write(executable, `fixture-${product}`);
		executables[product] = realpathSync(executable);
		if (product !== "cottontail" || !options.missingMetadata) {
			write(join(releaseRoot, `${product}-release.json`), JSON.stringify({
				product, version: product === "cottontail" ? options.metadataVersion ?? version : version,
				channel: product === "cottontail" ? options.metadataChannel ?? "canary" : "canary", revision: "a".repeat(40),
			}));
		}
	}
	const selectedProjects = [];
	const bunProjects = [];
	const calls = [];
	const runCommand = (command, args, cwd, env) => {
		calls.push({ command, args, cwd, env });
		if (command === "hutch") {
			if (args[0] === "self") { assert.deepEqual(args, ["self", "path", environment.EXPECTED_HUTCH_VERSION]); return executables.hutch; }
			if (args[0] === "--version") return environment.EXPECTED_HUTCH_VERSION;
			if (args[0] === "-p") {
				assert.deepEqual(env, { HUTCH_RUNTIME: undefined }, "the default runner probe must remove an ambient forced runtime");
				bunProjects.push(cwd);
				return JSON.stringify(options.scriptIdentity ?? { bun: "1.4.0" });
			}
			assert.deepEqual(args, [join(root, "package", "scripts", "release-runtime-probe.mjs")]);
			assert.deepEqual(env, { HUTCH_RUNTIME: "cottontail" });
			selectedProjects.push(cwd);
			return `ELECTROBUN_RUNTIME_PROVENANCE=${JSON.stringify({ cottontail: options.selectedVersion ?? environment.EXPECTED_COTTONTAIL_VERSION })}`;
		}
		if (command === executables.hutch) {
			if (args[0] === "--version") return environment.EXPECTED_HUTCH_VERSION;
			if (args[1] === "version") return options.pairedVersion ?? environment.EXPECTED_PAIRED_COTTONTAIL_VERSION;
			assert.deepEqual(args, ["cottontail", "path"]);
			return executables.cottontail;
		}
		// The executable version probe uses PowerShell on Windows, direct spawn elsewhere.
		if (process.platform === "win32") {
			assert.equal(command, "powershell.exe");
			assert.equal(env.ELECTROBUN_RELEASE_COTTONTAIL, executables.cottontail);
		} else {
			assert.equal(command, executables.cottontail);
			assert.deepEqual(args, ["--version"]);
		}
		return options.executableVersion ?? environment.EXPECTED_PAIRED_COTTONTAIL_VERSION;
	};
	return { root, environment, runCommand, selectedProjects, bunProjects, calls, executables };
}

test("Bun-only provenance executes Bun and pinned Hutch while retaining both artifact metadata and hashes", (t) => {
	const fixture = createProvenanceFixture(t, { selectedVersion: "wrong", executableVersion: "wrong" });
	const logs = [];
	runReleaseToolchainCli(["--bun-only"], { ...fixture.environment, HUTCH_RUNTIME: "bun" }, {
		...fixture,
		runCommand(command, args, cwd, env) {
			assert.notEqual(command, fixture.executables.cottontail, "must not execute Cottontail");
			assert.notEqual(command, "powershell.exe", "must not execute the Windows Cottontail version wrapper");
			assert.ok(!args.includes(join(fixture.root, "package", "scripts", "release-runtime-probe.mjs")));
			assert.notEqual(env?.HUTCH_RUNTIME, "cottontail", "must not select Cottontail as a runtime");
			return fixture.runCommand(command, args, cwd, env);
		},
		log(message) { logs.push(message); },
	});
	assert.deepEqual(fixture.bunProjects, ["package", "kitchen", "docs"].map(project => join(fixture.root, project)));
	assert.deepEqual(fixture.selectedProjects, []);
	assert.ok(fixture.calls.some(({ command, args }) => command === fixture.executables.hutch && args[0] === "--version"));
	for (const product of ["hutch", "cottontail"]) {
		const hash = createHash("sha256").update(`fixture-${product}`).digest("hex");
		assert.ok(logs.some(log => log.includes(fixture.executables[product]) && log.includes(`sha256 ${hash}`)), `${product} artifact hash remains reported`);
	}
	assert.match(logs.at(-1), /--bun-only.*execution probes omitted/);
});

test("Bun-only mode accepts only its exact runtime override and never relaxes other overrides", (t) => {
	const fixture = createProvenanceFixture(t);
	const options = { ...fixture, log() {} };
	for (const flags of [["--bun-only"], ["--template-pairing", "--bun-only"], ["--bun-only", "--template-pairing"]]) {
		for (const runtime of [undefined, "bun"]) {
			runReleaseToolchainCli(flags, { ...fixture.environment, HUTCH_RUNTIME: runtime }, options);
		}
		for (const runtime of ["", "Bun", " bun", "cottontail", "node"]) {
			assert.throws(() => runReleaseToolchainCli(flags, { ...fixture.environment, HUTCH_RUNTIME: runtime }, options), /HUTCH_RUNTIME must be unset/);
		}
		for (const name of ["HUTCH_ENGINE_BINARY", "DASH_COTTONTAIL", "COTTONTAIL_BINARY", "DASH_COTTONTAIL_SELECTOR", "DASH_USE_LOCAL_COTTONTAIL", "DASH_ARTIFACTS_BASE_URL", "DASH_RELEASE_OFFLINE"]) {
			for (const value of ["override", ""]) {
				assert.throws(() => runReleaseToolchainCli(flags, { ...fixture.environment, HUTCH_RUNTIME: "bun", [name]: value }, options), new RegExp(`${name} must be unset`));
			}
		}
	}
	for (const flags of [[], ["--template-pairing"]]) {
		for (const runtime of ["bun", "cottontail", ""]) {
			assert.throws(() => runReleaseToolchainCli(flags, { ...fixture.environment, HUTCH_RUNTIME: runtime }, options), /HUTCH_RUNTIME must be unset/);
		}
	}
	for (const flags of [["--bun-only", "--bun-only"], ["--template-pairing", "--template-pairing"], ["--bun-only", "--unknown"], ["--bun-only=true"]]) {
		assert.throws(() => runReleaseToolchainCli(flags, fixture.environment, options), /usage:/);
	}
});

test("Bun-only mode still rejects a wrong default runtime, catalog pair or artifact metadata", (t) => {
	for (const [fixtureOptions, expectedError] of [
		[{ scriptIdentity: { cottontail: "0.7.2-canary.7" } }, /default Bun script runner must be an exact SemVer/],
		[{ scriptIdentity: { bun: "1.4.0", cottontail: "0.7.2-canary.7" } }, /scripts must default to Bun/],
		[{ pairedVersion: "0.7.2-canary.6" }, /paired Cottontail release: expected/],
		[{ missingMetadata: true }, /missing release metadata/],
		[{ metadataVersion: "0.7.2-canary.6" }, /cottontail metadata version: expected/],
		[{ metadataChannel: "production" }, /cottontail metadata channel: expected/],
	]) {
		const fixture = createProvenanceFixture(t, fixtureOptions);
		assert.throws(() => runReleaseToolchainCli(["--bun-only"], { ...fixture.environment, HUTCH_RUNTIME: "bun" }, { ...fixture, log() {} }), expectedError);
	}
	const fixture = createProvenanceFixture(t);
	const options = { ...fixture, log() {} };
	const sourcePath = join(fixture.root, "package", "src", "shared", "cottontail-version.ts");
	writeFileSync(sourcePath, 'export const COTTONTAIL_VERSION = "0.7.2-canary.6";\n');
	assert.throws(() => runReleaseToolchainCli(["--bun-only"], fixture.environment, options), /source app Cottontail pin: expected/);
	writeFileSync(sourcePath, 'export const COTTONTAIL_VERSION = "0.7.2-canary.7";\n');
	writeFileSync(join(fixture.root, "package", "dist", "native-devkit.json"), JSON.stringify({ toolchains: { bun: { defaultVersion: "1.4.0" }, cottontail: { defaultVersion: "0.7.2-canary.6" } } }));
	assert.throws(() => runReleaseToolchainCli(["--bun-only"], fixture.environment, options), /emitted app Cottontail pin: expected/);
});

test("release provenance accepts Hutch .9 paired with catalog Cottontail .7", (t) => {
	const fixture = createProvenanceFixture(t);
	verifyReleaseToolchain(fixture.environment, { ...fixture, log() {} });
	assert.deepEqual(fixture.selectedProjects, ["package", "kitchen", "docs"].map(project => join(fixture.root, project)));
});

test("template publication rejects Hutch .8 paired with .6 despite a valid explicit project/app .7 selector", (t) => {
	const fixture = createProvenanceFixture(t, { hutchVersion: "0.28.0-canary.8", expectedPairedVersion: "0.7.2-canary.6" });
	const mismatch = /template catalog requires Cottontail 0\.7\.2-canary\.7, but Hutch 0\.28\.0-canary\.8 is paired with 0\.7\.2-canary\.6/;
	assert.throws(() => verifyReleaseToolchain(fixture.environment, { ...fixture, log() {} }), mismatch);
	assert.throws(() => runReleaseToolchainCli(["--template-pairing"], fixture.environment, { ...fixture, log() {} }), mismatch);
	assert.deepEqual(fixture.selectedProjects, [], "incompatibility must stop publication before project runtime probes");
});

test("early template CLI verifies the actual compiled pair without dependencies or built devkit", (t) => {
	const fixture = createProvenanceFixture(t);
	rmSync(join(fixture.root, "package", "dist", "native-devkit.json"));
	rmSync(join(fixture.root, "package", "src", "shared", "cottontail-version.ts"));
	runReleaseToolchainCli(["--template-pairing"], fixture.environment, { ...fixture, log() {} });
	assert.deepEqual(fixture.selectedProjects, []);
	const wrongPair = createProvenanceFixture(t, { pairedVersion: "0.7.2-canary.6" });
	assert.throws(() => runReleaseToolchainCli(["--template-pairing"], wrongPair.environment, { ...wrongPair, log() {} }), /paired Cottontail release: expected "0\.7\.2-canary\.7", got "0\.7\.2-canary\.6"/);
	assert.throws(() => runReleaseToolchainCli(["--unknown"], fixture.environment), /usage:/);
});

test("template compatibility leaves the separately selected app runtime independent", (t) => {
	const fixture = createProvenanceFixture(t, { appVersion: "0.7.2-canary.6" });
	verifyReleaseToolchain(fixture.environment, { ...fixture, log() {} });
});

test("independent compiled-pair provenance rejects wrong versions and missing or wrong-channel metadata", (t) => {
	for (const [options, expectedError] of [
		[{ pairedVersion: "0.7.2-canary.6" }, /paired Cottontail release: expected/],
		[{ executableVersion: "0.7.2-canary.6" }, /paired Cottontail executable: expected/],
		[{ missingMetadata: true }, /missing release metadata/],
		[{ metadataVersion: "0.7.2-canary.6" }, /cottontail metadata version: expected/],
		[{ metadataChannel: "production" }, /cottontail metadata channel: expected/],
	]) {
		const fixture = createProvenanceFixture(t, options);
		assert.throws(() => verifyReleaseToolchain(fixture.environment, { ...fixture, log() {} }), expectedError);
	}
});

test("a valid compiled pair cannot hide selection of the wrong project runtime", (t) => {
	const fixture = createProvenanceFixture(t, { selectedVersion: "0.7.2-canary.6" });
	assert.throws(() => verifyReleaseToolchain(fixture.environment, { ...fixture, log() {} }), /selected Cottontail: expected "0\.7\.2-canary\.7", got "0\.7\.2-canary\.6"/);
});

test("release provenance requires an exact compiled-pair expectation before probing", () => {
	for (const paired of [undefined, "canary", "^0.7.2"]) {
		assert.throws(() => verifyReleaseToolchain({ EXPECTED_HUTCH_VERSION: "0.28.0-canary.8",
			EXPECTED_COTTONTAIL_VERSION: "0.7.2-canary.7", EXPECTED_APP_COTTONTAIL_VERSION: "0.7.2-canary.7",
			EXPECTED_PAIRED_COTTONTAIL_VERSION: paired,
		}), /EXPECTED_PAIRED_COTTONTAIL_VERSION must be an exact SemVer/);
	}
});

test("release provenance probes the exact Hutch engine's compiled Cottontail pair", () => {
	const verifier = readFileSync(
		new URL("./verify-release-toolchain.mjs", import.meta.url),
		"utf8",
	);
	assert.match(
		verifier,
		/runCommand\(hutchExecutable, \["cottontail", "version"\], root\)/,
	);
	assert.match(
		verifier,
		/runCommand\(hutchExecutable, \["cottontail", "path"\], root\)/,
	);
	assert.doesNotMatch(
		verifier,
		/run\("hutch", \["cottontail", "(?:version|path)", expectedCottontailChannel\]/,
	);
});

test("release CI verifies provenance before all six Kitchen builds", () => {
	// Normalize CRLF -> LF: on Windows runners Git checks the workflow out with
	// CRLF, which breaks the explicit `\n` line separators in the regexes below.
	const workflow = readFileSync(
		new URL("../../.github/workflows/release.yml", import.meta.url),
		"utf8",
	).replace(/\r\n/g, "\n");
	const installAction = readFileSync(
		new URL("../../.github/actions/install-hutch/action.yml", import.meta.url),
		"utf8",
	).replace(/\r\n/g, "\n");
	assert.match(installAction, /installed_name=hutch[\s\S]*installed_name=hutch-canary/);
	assert.match(installAction, /printf '#!\/bin\/sh\\nexec "%s" "\$@"\\n'/);
	assert.match(installAction, /"hutch-canary\.exe"[\s\S]*"hutch\.exe"/);
	assert.equal((installAction.match(/HUTCH_ACTIVE_CHANNEL=/g) ?? []).length, 2);
	const buildStart = workflow.indexOf("\n  build:\n");
	assert.notEqual(buildStart, -1, "the release build job must exist");
	const buildJob = workflow.slice(buildStart + 1).split(/\n(?=  [\w-]+:\n)/, 1)[0];
	const primaryCondition = "(matrix.platform == 'darwin' && matrix.arch == 'arm64') || (matrix.platform != 'darwin' && matrix.arch == 'x64')";
	const namedBuildStep = (name) => {
		const start = buildJob.indexOf(`      - name: ${name}\n`);
		assert.notEqual(start, -1, `Missing release build step: ${name}`);
		const end = buildJob.indexOf("\n      - name:", start + 1);
		return buildJob.slice(start, end === -1 ? undefined : end);
	};
	const matrixStart = workflow.indexOf("        include:", buildStart);
	const matrix = workflow.slice(matrixStart, workflow.indexOf("    runs-on:", matrixStart));
	assert.equal((matrix.match(/^          - os:/gm) ?? []).length, 6);
	for (const runner of [
		"macos-26",
		"macos-15-intel",
		"ubuntu-24.04",
		"ubuntu-24.04-arm",
		"windows-2022",
		"windows-11-arm",
	]) {
		assert.match(matrix, new RegExp(`^          - os: ${runner}$`, "m"));
	}
	assert.match(buildJob, /^    needs: \[managed-services, windows-core\]$/m);
	assert.match(
		buildJob,
		/^    strategy:\n      fail-fast: false\n      matrix:/m,
		"all release build platforms should finish their test jobs after another platform fails",
	);
	assert.match(
		workflow,
		/^      - name: Test npm bootstrap and release tooling\n        run: hutch test:npm-bootstrap\n        working-directory: package$/m,
		"the portable npm bootstrap suite should run on every release build platform",
	);
	for (const [name, testFile] of [
		["Test Kitchen AUTO_RUN exit propagation", "src/test-framework/auto-run-exit.test.ts"],
		["Test Kitchen renderer requirements", "src/test-framework/requirements.test.ts"],
		["Test Kitchen result summary", "src/test-runner/test-summary.test.ts"],
		["Test Kitchen quit exit codes", "../package/src/sdks/main/__tests__/utils-quit-exit-code.test.ts"],
	]) {
		const step = namedBuildStep(name);
		assert.equal(step.match(/^        if: (.+)$/m)?.[1], `\${{ !cancelled() && (${primaryCondition}) }}`,
			`${testFile} should run on all primary OS targets even after another test fails`);
		assert.match(
			step,
			new RegExp(
				`^        run: node \\.\\./package/scripts/run-bun-test\\.js ${testFile.replaceAll("/", "\\/").replaceAll(".", "\\.")}\\n        working-directory: kitchen$`,
				"m",
			),
			`${testFile} must retain its actual test command`,
		);
	}

	// The workflow env must mirror the canonical pragma pin, whatever it is.
	const pins = parseHutchPragma(
		readFileSync(new URL("../hutch.config.ts", import.meta.url), "utf8"),
	);
	for (const project of ["kitchen", "docs", ".github/actions/managed-compiler"]) {
		assert.deepEqual(
			parseHutchPragma(
				readFileSync(new URL(`../../${project}/hutch.config.ts`, import.meta.url), "utf8"),
				`${project}/hutch.config.ts`,
			),
			pins,
			`${project} toolchain pins must match package/hutch.config.ts before tagging; run node package/scripts/sync-release-toolchain-pins.mjs`,
		);
	}
	const exact = (version) => version.replaceAll(".", "\\.").replaceAll("+", "\\+");
	assert.match(
		workflow,
		new RegExp(`^      EXPECTED_HUTCH_VERSION: '${exact(pins.hutch)}'$`, "m"),
	);
	assert.match(
		workflow,
		new RegExp(`^      EXPECTED_COTTONTAIL_VERSION: '${exact(pins.cottontail)}'$`, "m"),
	);
	const appVersion = parseAppCottontailVersion(readFileSync(
		new URL("../src/shared/cottontail-version.ts", import.meta.url), "utf8",
	));
	assert.equal((workflow.match(/^      EXPECTED_PAIRED_COTTONTAIL_VERSION: '[^']+'$/gm) ?? []).length, 1);
	assert.match(
		workflow,
		new RegExp(`^      EXPECTED_APP_COTTONTAIL_VERSION: '${exact(appVersion)}'$`, "m"),
	);
	for (const lifecycleToken of [
		"test:linux-extractor",
		"test:macos-uninstaller",
		"test:windows-uninstaller",
		"test:updater-lifecycle",
		"test-updater-lifecycle.mjs",
	]) {
		assert.equal(
			workflow.includes(lifecycleToken),
			false,
			`${lifecycleToken} must remain opt-in rather than running for every release`,
		);
	}
	assert.match(
		workflow,
		/^      - name: Install Hutch\n        uses: \.\/\.github\/actions\/install-hutch\n        with:\n          channel: \$\{\{ contains\(env\.EXPECTED_HUTCH_VERSION, '-'\) && 'canary' \|\| 'production' \}\}$/m,
	);
	assert.match(workflow, /^      - name: Verify template toolchain compatibility\n        run: node package\/scripts\/verify-release-toolchain\.mjs --template-pairing --bun-only$/m);
	const templateCompatibility = workflow.indexOf("      - name: Verify template toolchain compatibility", buildStart);
	assert.ok(templateCompatibility > workflow.indexOf("      - name: Install Hutch", buildStart));
	assert.ok(templateCompatibility < workflow.indexOf("      - name: Install dependencies", buildStart),
		"Hutch init's catalog contract must be verified before dependency installation and native builds");
	const installKitchen = namedBuildStep("Install Kitchen dependencies");
	assert.match(installKitchen, /^        run: hutch run install$/m);
	assert.match(installKitchen, /^        working-directory: kitchen$/m);
	assert.doesNotMatch(installKitchen, /^        (?:if|continue-on-error):/m);
	const prepareKitchen = namedBuildStep("Prepare Kitchen against local devkit");
	assert.doesNotMatch(prepareKitchen, /^        (?:if|continue-on-error):/m,
		"All six native Kitchen builds must prepare against their freshly built devkit");
	assert.match(prepareKitchen, /^        run: hutch electrobun prepare$/m);
	assert.match(prepareKitchen, /^        working-directory: kitchen$/m);
	assert.match(prepareKitchen, /^          HUTCH_ELECTROBUN_DEVKIT_ROOT: \$\{\{ github\.workspace \}\}\/package\/dist$/m);
	const typecheckKitchen = namedBuildStep("Typecheck Kitchen against local devkit");
	assert.equal(typecheckKitchen.match(/^        if: (.+)$/m)?.[1], primaryCondition,
		"Shared Kitchen typechecking belongs to the three primary OS targets");
	assert.match(typecheckKitchen, /^        run: node \.\.\/package\/node_modules\/typescript\/bin\/tsc --noEmit$/m);
	assert.match(typecheckKitchen, /^        working-directory: kitchen$/m);
	assert.ok(buildJob.indexOf(installKitchen) < buildJob.indexOf(prepareKitchen));
	assert.ok(buildJob.indexOf(prepareKitchen) < buildJob.indexOf(typecheckKitchen));
	assert.ok(buildJob.indexOf(typecheckKitchen) < buildJob.indexOf("      - name: Build Kitchen"));
	const macCleanupStart = workflow.indexOf(
		"      - name: Free disk space (macOS)",
	);
	const macCleanup = workflow.slice(
		macCleanupStart,
		workflow.indexOf("\n      - name:", macCleanupStart + 1),
	);
	assert.match(
		macCleanup,
		/selected_xcode_root="\$\(cd "\$\(xcode-select -p\)\/\.\.\/\.\." && pwd -P\)"/,
		"macOS cleanup must resolve and preserve the selected Xcode",
	);
	assert.match(
		macCleanup,
		/for xcode_root in \/Applications\/Xcode_\*\.app; do\n            \[\[ -d "\$xcode_root" && ! -L "\$xcode_root" \]\] \|\| continue/,
		"macOS cleanup must only consider real versioned Xcode directories",
	);
	assert.match(
		macCleanup,
		/case "\$resolved_xcode_root" in\n              \/Applications\/Xcode_\*\.app\) ;;[\s\S]*?if \[\[ "\$resolved_xcode_root" != "\$selected_xcode_root" \]\]; then\n              echo "Removing unused Xcode: \$resolved_xcode_root"\n              sudo rm -rf "\$resolved_xcode_root"/,
		"macOS cleanup must not remove the selected Xcode",
	);

	const provenance = workflow.indexOf(
		"      - name: Verify pinned Hutch and Cottontail provenance",
	);
	const build = workflow.indexOf("      - name: Build Kitchen");
	const validate = workflow.indexOf("      - name: Validate Kitchen artifacts");
	const kitchenTests = workflow.indexOf("      - name: Test Kitchen artifact contracts");
	assert.ok(kitchenTests !== -1 && kitchenTests < build,
		"Kitchen artifact contracts must run before expensive builds and publication");
	assert.match(workflow.slice(kitchenTests, workflow.indexOf("\n      - name:", kitchenTests + 1)),
		/run: hutch test:kitchen-artifacts\n        working-directory: package/);
	assert.ok(provenance !== -1 && provenance < build);
	assert.match(workflow.slice(provenance, build), /run: node \.\.\/package\/scripts\/verify-release-toolchain\.mjs --bun-only\n/);
	assert.equal(
		workflow.slice(provenance, build).match(/^      - name:/gm)?.length,
		1,
		"the live provenance gate must be the direct predecessor of the Kitchen build",
	);
	assert.ok(build !== -1 && build < validate);
	const buildStep = workflow.slice(
		build,
		workflow.indexOf("\n      - name:", build + 1),
	);
	assert.doesNotMatch(buildStep, /^        (?:if|continue-on-error):/m,
		"The native Kitchen build must remain required for every matrix target");
	assert.match(
		buildStep,
		/^          HUTCH_ELECTROBUN_DEVKIT_ROOT: \$\{\{ github\.workspace \}\}\/package\/dist$/m,
		"Kitchen must bootstrap against the core/devkit built earlier in the same job",
	);
	assert.equal(
		(workflow.match(/HUTCH_ELECTROBUN_DEVKIT_ROOT/g) ?? []).length,
		2,
		"the local devkit override must remain scoped to Kitchen preparation and building",
	);
});

test("default app Bun provenance matches the devkit independently of Cottontail", () => {
  const source = 'export const BUN_VERSION = "1.4.0";';
  assert.equal(verifyAppBunVersion({source, manifest:{toolchains:{bun:{defaultVersion:"1.4.0"}}}}), "1.4.0");
  assert.throws(() => verifyAppBunVersion({source, manifest:{toolchains:{bun:{defaultVersion:"1.3.10"}}}}), /emitted app Bun pin/);
});
