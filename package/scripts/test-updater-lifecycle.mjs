#!/usr/bin/env node

import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import {
	chmodSync,
	copyFileSync,
	cpSync,
	createReadStream,
	existsSync,
	lstatSync,
	mkdirSync,
	mkdtempSync,
	readFileSync,
	readdirSync,
	realpathSync,
	renameSync,
	rmSync,
	statSync,
	writeFileSync,
} from "node:fs";
import { createServer } from "node:http";
import { homedir, tmpdir } from "node:os";
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";

import { systemTarBinary } from "./windows-tar.mjs";
import { macosZigTarget } from "./macos-release.js";
import { updaterLifecycleBuildTarget, updaterLifecycleHutchBinary } from "./updater-lifecycle-target.mjs";
import { assertRecipeMatchesInstalled, readCompressedTarIdentity } from "./archive-recipe-test-utils.mjs";
import { assertLifecycleInstallation, assertLifecycleProfile, loadLifecycleHost } from "./updater-lifecycle-host.mjs";
import { inspectLifecycleChecksum, publishLifecycleReleaseFiles } from "./updater-lifecycle-artifacts.mjs";
import { parseUpdaterLifecycleBackend, parseWindowsLifecycleMode, updaterLifecycleFixturePath, writeUpdaterLifecycleControl, updaterLifecycleRuntimeControl, updaterLifecycleLaunchEnvironment } from "./updater-lifecycle-fixture.mjs";
import { parseMacosExpandedMode, snapshotMacosBundle, expandedLifecycleUpdatePlan, writeExpandedPostWrapHook } from "./updater-lifecycle-macos.mjs";
import { runLifecycleCommand, snapshotLifecycleTree } from "./updater-lifecycle-diagnostics.mjs";
import { createWindowsTestSigner, windowsSigningTargets } from "./windows-signing-test.mjs";
import { markWindowsRecoveryRequests, startWindowsUpdateBlocker } from "./updater-lifecycle-windows-blocker.mjs";
import { assertOnlyHeldWindowsInstance, startWindowsExtraInstance, windowsProcessesAtImages } from "./updater-lifecycle-windows-extra-instance.mjs";

const FOCUSES = new Set(["build", "install", "install-uninstall", "update", "uninstall", "full"]);
const INITIAL_VERSION = "1.0.0";
const INTERMEDIATE_VERSION = "2.0.0";
const PATCH_TARGET_VERSION = "3.0.0";
const FALLBACK_TARGET_VERSION = "4.0.0";
const RELEASE_VERSIONS = [
	INITIAL_VERSION,
	INTERMEDIATE_VERSION,
	PATCH_TARGET_VERSION,
	FALLBACK_TARGET_VERSION,
];
const CHANNEL = "stable";
const DEFAULT_TIMEOUT_MS = 5 * 60_000;
const RESULT_PATTERN = /^\.electrobun-update-([0-9a-f]{32})\.result\.json$/;
const PLAN_PATTERN = /^\.electrobun-update-([0-9a-f]{32})\.json$/;

const packageRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const backendOptions = parseUpdaterLifecycleBackend(process.argv.slice(2));
const backend = backendOptions.backend;
const windowsOptions = parseWindowsLifecycleMode(backendOptions.args);
const windowsSigning = windowsOptions.signing;
const windowsHeadless = windowsOptions.headless;
const macosOptions = parseMacosExpandedMode(windowsOptions.args);
const macosExpanded = macosOptions.expanded;
const updatePlan = expandedLifecycleUpdatePlan(macosExpanded);
const fixtureTemplate = updaterLifecycleFixturePath(packageRoot, backend);
const packageJson = JSON.parse(readFileSync(join(packageRoot, "package.json"), "utf8"));
const packageHutchPragma = readFileSync(
	join(packageRoot, "hutch.config.ts"),
	"utf8",
).split(/\r?\n/, 1)[0];
const focus = parseFocus(macosOptions.args);
const token = randomBytes(6).toString("hex");
const identifier = `dev.example.updater-lifecycle.${token}`;
const appName = `UpdaterLifecycleE2E-${token}`;
const artifactAppName = appName;
const temporaryBase = realpathSync(tmpdir());
const temporaryRoot = realpathSync(
	mkdtempSync(join(temporaryBase, `updater-lifecycle-e2e-${token}-`)),
);
const releaseRoot = join(temporaryRoot, "releases");
const serverRoot = join(temporaryRoot, "server");
const signalDirectory = join(temporaryRoot, "signals");
const eventLogPath = join(signalDirectory, "events.jsonl");
const failurePath = join(signalDirectory, "failure.json");
const patchRelaunchSentinelPath = join(signalDirectory, "v3-relaunched.json");
const fallbackRelaunchSentinelPath = join(signalDirectory, "v4-relaunched.json");
const updateActivationPath = join(signalDirectory, "activate-update");
const bootstrapVerificationPath = join(signalDirectory, "verify-v2-bootstrap");
const identityProbePath = join(signalDirectory, "probe-installation");
const managedExitPath = join(signalDirectory, "finish-managed-launch");
const windowsRetryPath = join(signalDirectory, "retry-blocked-update.json");
const directBun = backend === "bun" && !process.env.ELECTROBUN_UPDATER_E2E_HOST_ADAPTER;
const windowsBlockerCoverage = process.platform === "win32" && directBun;
const liveHelper = directBun && ["full", "update", "build"].includes(focus);
const executableSuffix = process.platform === "win32" ? ".exe" : "";
let hutchLauncher = updaterLifecycleHutchBinary();
let hutchEngine = process.env.HUTCH_ENGINE_BINARY;
const timeoutMs = Number(
	process.env.ELECTROBUN_UPDATER_E2E_TIMEOUT_MS || DEFAULT_TIMEOUT_MS,
);
const relaunchTimeoutMs = Number(
	process.env.ELECTROBUN_UPDATER_E2E_RELAUNCH_TIMEOUT_MS || timeoutMs,
);
const keepTemporary = process.env.ELECTROBUN_UPDATER_E2E_KEEP === "1";
const v1CompatibilitySimulationEnabled =
	!macosExpanded && process.env.ELECTROBUN_UPDATER_E2E_MIGRATION !== "0";
const devkitRoot = resolve(
	process.env.HUTCH_ELECTROBUN_DEVKIT_ROOT || join(packageRoot, "dist"),
);

assert.equal(FOCUSES.has(focus), true, `unsupported focus ${JSON.stringify(focus)}`);
assert.match(
	packageHutchPragma,
	/^\/\/ @hutch cli=\S+ cottontail=\S+$/,
	"package Hutch config must start with the exact project pragma",
);
assert.doesNotMatch(appName, /electrobun/i, "fixture display name must be neutral");
assert.doesNotMatch(identifier, /electrobun/i, "fixture identifier must be neutral");
assert.equal(
	Number.isFinite(timeoutMs) && timeoutMs >= 10_000,
	true,
	"ELECTROBUN_UPDATER_E2E_TIMEOUT_MS must be at least 10000",
);
assert.equal(
	Number.isFinite(relaunchTimeoutMs) && relaunchTimeoutMs >= 10_000,
	true,
	"ELECTROBUN_UPDATER_E2E_RELAUNCH_TIMEOUT_MS must be at least 10000",
);
assert.equal(
	existsSync(join(devkitRoot, "native-devkit.json")),
	true,
	`local Electrobun devkit is missing at ${devkitRoot}; run hutch build:release first`,
);
const devkitManifest = readJson(join(devkitRoot, "native-devkit.json"));
const fixtureTarget = updaterLifecycleBuildTarget({ manifest: devkitManifest });
const runtimeControl = updaterLifecycleRuntimeControl(backend, devkitManifest);

const platform = platformAdapter();
const profile = platform.createProfile(temporaryRoot, identifier);
profile.environment = updaterLifecycleLaunchEnvironment(backend, profile.environment);
const channelRoot = profile.channelRoot;
const appBundlePath = platform.appBundlePath(profile, appName, channelRoot);
const expectedBrowserProfileRoot =
	process.platform === "linux"
		? join(
				profile.home,
				".cache",
				identifier,
				basename(channelRoot),
				"CEF",
			)
		: join(channelRoot, "CEF");
const requests = [];
const backgroundChildren = new Set();
const windowsBlockers = new Set();
const pendingWindowsSnapshots = new Set();
let launcherFailure;
let installed = false;
let uninstallVerified = false;
let uninstallAttempt = null;
const completedUpdateResults = [];
let cleanupManifest;
const cleanupTransactionIds = new Set();
let server;
let lifecycleHost;
let installationId;
let windowsTestSigner;

function parseFocus(args) {
	let selected = process.env.ELECTROBUN_UPDATER_E2E_FOCUS || "full";
	for (const arg of args) {
		if (arg === "--help") {
			console.log(
				"Usage: node scripts/test-updater-lifecycle.mjs [--backend=bun|cottontail|zig] [--focus=build|install|install-uninstall|update|uninstall|full] [--windows-signing] [--windows-headless] [--macos-expanded]\n" +
					"--focus=install-uninstall requires --backend=zig: build only the initial release, verify its installed application starts and exits, then verify uninstall cleanup without updates.\n" +
					"--windows-headless uses a signed headless installer for the initial install; requires --windows-signing.\n" +
					"--macos-expanded verifies ad-hoc signed expanded bundles, a full first update, then a delta.\n" +
					"Environment: ELECTROBUN_UPDATER_E2E_HUTCH=<launcher> selects a local Hutch launcher; " +
					"HUTCH_ENGINE_BINARY=<engine> overrides its engine; " +
					"ELECTROBUN_UPDATER_E2E_HOST_ADAPTER=<module> supplies a managed test host; " +
					"ELECTROBUN_UPDATER_E2E_MIGRATION=0 disables the v1 manager/manifest compatibility simulation; " +
					"ELECTROBUN_UPDATER_E2E_KEEP=1 preserves the isolated temporary root.",
			);
			process.exit(0);
		}
		if (arg.startsWith("--focus=")) selected = arg.slice("--focus=".length);
		else throw new Error(`unknown argument: ${arg}`);
	}
	if (selected === "install-uninstall") {
		assert.equal(backend, "zig", "--focus=install-uninstall requires --backend=zig");
	}
	return selected;
}

function pathExists(path) {
	try {
		lstatSync(path);
		return true;
	} catch (error) {
		if (error?.code === "ENOENT") return false;
		throw error;
	}
}

async function removeTreeWithRetry(path, limit = 20_000) {
	const deadline = Date.now() + limit;
	for (;;) {
		try {
			rmSync(path, { recursive: true, force: true });
			return;
		} catch (error) {
			if (
				!["EACCES", "EBUSY", "ENOTEMPTY", "EPERM"].includes(error?.code) ||
				Date.now() >= deadline
			) {
				throw error;
			}
			await new Promise((resolvePromise) => setTimeout(resolvePromise, 250));
		}
	}
}

function normalized(path) {
	const value = resolve(path).replaceAll("\\", "/");
	return process.platform === "win32" ? value.toLowerCase() : value;
}

function assertWithin(root, candidate, label) {
	const fromRoot = relative(resolve(root), resolve(candidate));
	assert.equal(
		fromRoot === "" ||
			(!isAbsolute(fromRoot) &&
				!fromRoot.startsWith(`..${sep}`) &&
				fromRoot !== ".."),
		true,
		`${label} escaped the temporary root: ${candidate}`,
	);
}

function readJson(path) {
	return JSON.parse(readFileSync(path, "utf8"));
}

function writeSignalJson(path, value) {
	const partial = `${path}.${process.pid}.partial`;
	writeFileSync(partial, `${JSON.stringify(value)}\n`, "utf8");
	renameSync(partial, path);
}

function copyDirectoryContents(source, destination) {
	mkdirSync(destination, { recursive: true });
	for (const entry of readdirSync(source)) {
		const from = join(source, entry);
		const to = join(destination, entry);
		if (statSync(from).isDirectory()) cpSync(from, to, { recursive: true });
		else copyFileSync(from, to);
	}
}

function listFilesRecursively(root) {
	const files = [];
	const visit = (directory) => {
		for (const entry of readdirSync(directory, { withFileTypes: true })) {
			const path = join(directory, entry.name);
			if (entry.isDirectory()) visit(path);
			else if (entry.isFile()) files.push(path);
		}
	};
	visit(root);
	return files;
}

function exactlyOne(values, label) {
	assert.equal(values.length, 1, `${label}: expected one, found ${values.length}`);
	return values[0];
}

function commandText(command, args) {
	return [command, ...args].map((part) => JSON.stringify(part)).join(" ");
}

function run(command, args = [], options = {}) {
	const display = options.label || commandText(command, args);
	console.log(`[updater-e2e] ${display}`);
	return runLifecycleCommand(command, args, {
		cwd: options.cwd || temporaryRoot,
		env: options.env || process.env,
		label: display,
		timeout: options.timeout || timeoutMs,
		echo: options.echo,
	});
}

async function prepareHutch() {
	const explicitLauncher = process.env.ELECTROBUN_UPDATER_E2E_HUTCH || process.env.HUTCH_BINARY;
	if (explicitLauncher) {
		hutchLauncher = resolve(explicitLauncher);
		if (!hutchEngine) {
			const adjacentEngine = join(
				dirname(hutchLauncher),
				`hutch-engine${executableSuffix}`,
			);
			if (pathExists(adjacentEngine)) hutchEngine = adjacentEngine;
		}
	}

	if (hutchLauncher !== "hutch") {
		assert.equal(pathExists(hutchLauncher), true, `Hutch launcher is missing: ${hutchLauncher}`);
	}
	if (hutchEngine) {
		hutchEngine = resolve(hutchEngine);
		assert.equal(pathExists(hutchEngine), true, `Hutch engine is missing: ${hutchEngine}`);
	}
	console.log(
		`[updater-e2e] Hutch launcher=${hutchLauncher}${hutchEngine ? ` engine=${hutchEngine}` : " (launcher-selected engine)"}`,
	);
}

function runStatus(command, args = [], options = {}) {
	return new Promise((resolvePromise, reject) => {
		const child = spawn(command, args, {
			cwd: options.cwd || temporaryRoot,
			env: options.env || process.env,
			stdio: "ignore",
			windowsHide: true,
		});
		const timer = setTimeout(() => child.kill(), options.timeout || 30_000);
		child.once("error", (error) => {
			clearTimeout(timer);
			reject(error);
		});
		child.once("exit", (code) => {
			clearTimeout(timer);
			resolvePromise(code);
		});
	});
}

function launch(command, args = [], options = {}) {
	const display = commandText(command, args);
	console.log(`[updater-e2e] launch ${display}`);
	const child = spawn(command, args, {
		cwd: options.cwd || dirname(command),
		env: options.env || process.env,
		stdio: ["ignore", "pipe", "pipe"],
		windowsHide: true,
	});
	backgroundChildren.add(child);
	child.stdout.on("data", (chunk) => process.stdout.write(`[fixture] ${chunk}`));
	child.stderr.on("data", (chunk) => process.stderr.write(`[fixture] ${chunk}`));
	child.once("error", (error) => {
		launcherFailure ??= new Error(
			`launched process ${display} failed to start: ${error.message}`,
			{ cause: error },
		);
	});
	child.once("exit", (code) => {
		child.lifecycleExitedAt = Date.now();
		backgroundChildren.delete(child);
		if (code !== null && code !== 0) {
			launcherFailure ??= new Error(
				`launched process ${display} exited with code ${code}`,
			);
		}
	});
	return child;
}

function assertLauncherHealthy(description) {
	if (launcherFailure) {
		throw new Error(
			`launcher failed while waiting for ${description}: ${launcherFailure.message}`,
			{ cause: launcherFailure },
		);
	}
}

async function logWindowsUpdateDiagnostics(description, { force = false } = {}) {
	if (process.platform !== "win32" || (!force && process.env.ELECTROBUN_UPDATER_E2E_DIAGNOSTICS !== "1")) return null;
	try {
		console.log(`[updater-e2e] ${description}; app TEMP=${profile.environment.TEMP}; relaunch limit=${relaunchTimeoutMs}ms`);
		return await run("powershell.exe", [
			"-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
			"-File", join(packageRoot, "scripts", "updater-windows-diagnostics.ps1"),
			"-ChannelRoot", channelRoot,
			...(completedUpdateResults.length ? ["-TransactionIdsCsv", completedUpdateResults.map(result => result.transaction_id).join(",")] : []),
		], { env: profile.environment, timeout: 20_000, echo: true, label: "Windows updater task/process snapshot" });
	} catch (error) {
		console.error(`[updater-e2e] Diagnostic snapshot failed: ${error.message}`);
		return { error: error.message, ...(error.commandResult ? { command: error.commandResult } : {}) };
	}
}

async function waitFor(description, predicate, limit = timeoutMs) {
	const deadline = Date.now() + limit;
	let nextDiagnostic = Date.now() + 30_000;
	while (Date.now() < deadline) {
		if (description.includes("relaunch") && Date.now() >= nextDiagnostic) {
			await logWindowsUpdateDiagnostics(`Waiting for ${description}`);
			nextDiagnostic = Date.now() + 60_000;
		}
		assertLauncherHealthy(description);
		if (pathExists(failurePath)) {
			throw new Error(
				`fixture reported failure while waiting for ${description}:\n${readFileSync(failurePath, "utf8")}`,
			);
		}
		const result = await predicate();
		if (result) return result;
		await new Promise((resolvePromise) => setTimeout(resolvePromise, 200));
	}
	throw new Error(`timed out waiting for ${description} after ${limit}ms`);
}

async function waitForOptional(predicate, limit) {
	const deadline = Date.now() + limit;
	while (Date.now() < deadline) {
		assertLauncherHealthy("optional fixture event");
		if (pathExists(failurePath)) {
			throw new Error(readFileSync(failurePath, "utf8"));
		}
		if (await predicate()) return true;
		await new Promise((resolvePromise) => setTimeout(resolvePromise, 100));
	}
	return false;
}

function recordedEvents() {
	if (!pathExists(eventLogPath)) return [];
	return readFileSync(eventLogPath, "utf8")
		.split(/\r?\n/)
		.filter(Boolean)
		.map((line) => JSON.parse(line));
}

function eventWasRecorded(event, version) {
	const events = recordedEvents();
	return events.some(
		(entry) =>
			entry.event === event &&
			(version === undefined || entry.version === version),
	);
}

// The witness stays alive for two minutes after EOF. Observe its death as
// soon as the app exits, independently of slow installation or relaunch.
async function verifyHelperShutdown(eventStart, version, vetoedHash, rollbackTransaction) {
	const event = rollbackTransaction ? "rollback-helper-ready" :
		vetoedHash === undefined ? "target-helper-ready" : "source-helper-survived-veto";
	const witness = await waitFor(`${event} in ${version}`, () =>
		recordedEvents().slice(eventStart).find(entry => entry.event === event), relaunchTimeoutMs);
	assert.equal(witness.version, version);
	assert.equal(witness.details.version, version, "installed helper must report its own release");
	assert.equal(witness.details.vetoedHash, vetoedHash);
	const pid = witness.details.pid;
	assert.ok(Number.isSafeInteger(witness.pid) && witness.pid > 0, "expected a fixture app PID");
	assert.ok(Number.isSafeInteger(pid) && pid > 0 && pid !== witness.pid, "expected an independent helper PID");
	function exited(id) {
		try { process.kill(id, 0); return false; }
		catch (error) { if (error?.code === "ESRCH") return true; throw error; }
	}
	await waitFor(`${version} app exit after ${event}`, () => exited(witness.pid), relaunchTimeoutMs);
	await waitFor(`${version} sidecar ${pid} cleanup after ${event}`, () => exited(pid), 5_000);
	if (rollbackTransaction) {
		const { transactionId, launcherPid } = witness.details;
		assert.equal(transactionId, rollbackTransaction);
		assert.ok(Number.isSafeInteger(launcherPid) && launcherPid > 0 && launcherPid !== witness.pid);
		await waitFor("restored Windows launcher exit", () => exited(launcherPid), 15_000);
	}
	return witness;
}

function createFixtureProject(projectRoot, builtVersion) {
	assertWithin(temporaryRoot, projectRoot, "fixture project");
	cpSync(fixtureTemplate, projectRoot, { recursive: true });
	if (windowsSigning) {
		copyFileSync(join(packageRoot, "..", "kitchen", "icon.iconset", "icon_32x32.png"), join(projectRoot, "src", "signing-icon.png"));
	}
	const fixtureHutchConfigPath = join(projectRoot, "hutch.config.ts");
	const fixtureHutchConfig = readFileSync(fixtureHutchConfigPath, "utf8");
	assert.match(
		fixtureHutchConfig,
		/^\/\/ @hutch cli=\S+ cottontail=\S+$/m,
		"fixture Hutch config is missing its replaceable pragma",
	);
	writeFileSync(
		fixtureHutchConfigPath,
		fixtureHutchConfig.replace(/^\/\/ @hutch[^\r\n]*$/m, packageHutchPragma),
		"utf8",
	);
	mkdirSync(signalDirectory, { recursive: true });
	const control = {
		runToken: token,
		identifier,
		builtVersion,
		...runtimeControl,
		...(backend === "zig" ? {} : { liveHelper }),
		initialVersion: INITIAL_VERSION,
		intermediateVersion: INTERMEDIATE_VERSION,
		patchTargetVersion: PATCH_TARGET_VERSION,
		fallbackTargetVersion: FALLBACK_TARGET_VERSION,
		channel: CHANNEL,
		channelRoot,
		appBundlePath,
		browserProfileRoot: expectedBrowserProfileRoot,
		signalDirectory,
		eventLogPath,
		failurePath,
		patchRelaunchSentinelPath,
		fallbackRelaunchSentinelPath,
		updateActivationPath,
		bootstrapVerificationPath,
		identityProbePath,
		managedExitPath,
		windowsRetryPath,
		windowsFixtureLifetimeMs: 2 * timeoutMs + 120_000,
		managedServices: Boolean(lifecycleHost),
	};
	writeUpdaterLifecycleControl(projectRoot, backend, control);
	if (macosExpanded) writeExpandedPostWrapHook(projectRoot, builtVersion);
}

function buildEnvironment(version, baseUrl) {
	const environment = {
		...fixtureTarget.environment,
		HUTCH_ELECTROBUN_DEVKIT_ROOT: devkitRoot,
		ELECTROBUN_UPDATER_E2E_SDK_VERSION: packageJson.version,
		ELECTROBUN_UPDATER_E2E_BACKEND: backend,
		ELECTROBUN_UPDATER_E2E_WITNESS: liveHelper ? `witness${executableSuffix}` : "",
		ELECTROBUN_UPDATER_E2E_VERSION: version,
		ELECTROBUN_UPDATER_E2E_NAME: appName,
		ELECTROBUN_UPDATER_E2E_IDENTIFIER: identifier,
		ELECTROBUN_UPDATER_E2E_BASE_URL: baseUrl,
		ELECTROBUN_SKIP_NOTARIZATION: "1",
		...lifecycleHost?.buildEnvironment,
		...windowsTestSigner?.environment,
		ELECTROBUN_UPDATER_E2E_MACOS_EXPANDED: macosExpanded ? "1" : "0",
		ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS: windowsHeadless ? "1" : "0",
		...(macosExpanded ? { ELECTROBUN_DEVELOPER_ID: "-" } : {}),
		...(windowsTestSigner ? { ELECTROBUN_UPDATER_E2E_SIGNING_ICON: "1" } : {}),
	};
	if (hutchEngine) environment.HUTCH_ENGINE_BINARY = hutchEngine;
	return environment;
}

async function buildRelease(version, baseUrl, label, previousRelease) {
	// Keep releases in separate project roots so neither Hutch nor the
	// main-process compiler can reuse an earlier entrypoint.
	const projectRoot = join(temporaryRoot, `project-${label}`);
	createFixtureProject(projectRoot, version);
	if (liveHelper) {
		// Compile for the kit even when Windows ARM runs an x64 Node host.
		const vendored = join(packageRoot, "vendors", "zig", `zig${executableSuffix}`);
		const compiler = process.env.ZIG_BINARY || process.env.ZIG || (existsSync(vendored) ? vendored : "zig");
		const zig = /[\\/]/.test(compiler) ? resolve(compiler) : compiler;
		const { arch, os } = fixtureTarget;
		const cpu = arch === "arm64" ? "aarch64" : "x86_64";
		const target = os === "macos" ? macosZigTarget(arch) : `${cpu}-${os === "win" ? "windows" : "linux"}-gnu`;
		await run(zig, ["cc", "-Os", "-target", target, `-DWITNESS_VERSION="${version}"`,
			"witness.c", "-o", `witness${executableSuffix}`], {
			cwd: join(projectRoot, "src"), label: `build installed ${target} sidecar for ${version}`,
		});
	}
	const releaseMarker = `Updater lifecycle fixture ${version}\n`;
	assert.equal(
		Buffer.byteLength(releaseMarker),
		Buffer.byteLength("Updater lifecycle fixture 1.0.0\n"),
		"release markers must remain equal-length to exercise content hashing",
	);
	writeFileSync(
		join(projectRoot, "src", "release-marker.txt"),
		releaseMarker,
		"utf8",
	);
	await run(hutchLauncher, ["electrobun", "build", "--env=stable"], {
		cwd: projectRoot,
		env: buildEnvironment(version, baseUrl),
		label: `build ${label} (${version})`,
		echo: true,
		timeout: 20 * 60_000,
	});
	const artifactRoot = join(projectRoot, "artifacts");
	assert.equal(pathExists(artifactRoot), true, `${label} artifact directory missing`);
	const destination = join(releaseRoot, label);
	copyDirectoryContents(artifactRoot, destination);
	const release = await inspectArtifacts(
		destination,
		version,
		label,
		previousRelease,
		projectRoot,
	);
	if (macosExpanded) {
		const builtApp = join(projectRoot, "build", `${CHANNEL}-${platform.updatePlatform}-${platform.updateArch}`, `${artifactAppName}.app`);
		await verifyExpandedBundle(builtApp, release, `${label} build output`);
		release.bundleSnapshot = snapshotMacosBundle(builtApp);
		const verificationRoot = join(temporaryRoot, `expanded-artifacts-${label}`);
		const archiveRoot = join(verificationRoot, "payload");
		mkdirSync(archiveRoot, { recursive: true });
		try {
			const tarPath = join(verificationRoot, "payload.tar");
			await run(join(devkitRoot, "zig-zstd"), ["decompress", "-i", release.archivePath, "-o", tarPath, "--no-timing"], { label: `decompress expanded ${label}` });
			await run(systemTarBinary(), ["-xf", tarPath, "-C", archiveRoot], { label: `extract expanded ${label}` });
			const archivedApp = join(archiveRoot, `${artifactAppName}.app`);
			await verifyExpandedBundle(archivedApp, release, `${label} update archive`);
		} finally { await removeTreeWithRetry(verificationRoot); }
	}
	// Signing verification expands the archives as well. Once inspected, keep
	// only published release artifacts rather than four duplicate build trees.
	if ((windowsSigning || macosExpanded) && !keepTemporary) await removeTreeWithRetry(projectRoot);
	return release;
}

async function inspectArtifacts(root, version, label, previousRelease, projectRoot) {
	const names = readdirSync(root);
	const releasePrefix = `${CHANNEL}-${platform.updatePlatform}-${platform.updateArch}`;
	const installerPrefix = `${platform.updatePlatform}-${platform.updateArch}-`;
	const updatePath = join(root, `${releasePrefix}-update.json`);
	assert.equal(pathExists(updatePath), true, `${label} stable update metadata`);
	assert.deepEqual(
		new Set(names.filter((name) => name.endsWith("-update.json"))),
		new Set([basename(updatePath)]),
		`${label} update metadata names`,
	);
	assert.deepEqual(
		new Set(names.filter((name) => name.endsWith("-update-v2.json"))),
		new Set(),
		`${label} must not emit a separate versioned update manifest`,
	);
	const metadata = readJson(updatePath);
	assert.equal(
		basename(metadata.artifact?.file || ""),
		metadata.artifact?.file,
		`${label} artifact filename must be a basename`,
	);
	const archivePath = join(root, metadata.artifact.file);
	assert.equal(pathExists(archivePath), true, `${label} full update archive`);
	const tarIdentity = await readCompressedTarIdentity(archivePath);
	const { checksumPath, checksum } = inspectLifecycleChecksum(root, releasePrefix, metadata, tarIdentity, label);
	const installerPath = exactlyOne(
		names.filter((name) => platform.isInstaller(name)).map((name) => join(root, name)),
		`${label} installer`,
	);
	const headlessInstallerPath = windowsHeadless
		? join(root, `${installerPrefix}${artifactAppName}-Headless-Setup.exe`)
		: undefined;
	if (headlessInstallerPath) {
		assert.equal(pathExists(headlessInstallerPath), true, `${label} headless installer artifact`);
	}
	assert.doesNotMatch(
		basename(installerPath),
		/electrobun/i,
		`${label} installer leaked a framework brand`,
	);
	assert.equal(
		basename(installerPath).startsWith(installerPrefix),
		true,
		`${label} stable installer must use the unprefixed main-release name`,
	);
	assert.equal(
		basename(installerPath).startsWith(`${CHANNEL}-`),
		false,
		`${label} stable installer unexpectedly has a channel prefix`,
	);
	assert.equal(metadata.schemaVersion, 1, `${label} metadata schema`);
	assert.equal(metadata.identifier, identifier, `${label} metadata identifier`);
	assert.equal(metadata.channel, CHANNEL, `${label} metadata channel`);
	assert.equal(metadata.version, version, `${label} metadata version`);
	assert.equal(metadata.platform, platform.updatePlatform, `${label} metadata platform`);
	assert.equal(metadata.arch, platform.updateArch, `${label} metadata arch`);
	assert.match(metadata.hash, /^[a-z0-9_-]+$/, `${label} metadata hash`);
	assert.equal(metadata.artifact?.file, basename(archivePath), `${label} artifact filename`);
	assert.equal(
		metadata.artifact.file.startsWith(`${releasePrefix}-`),
		true,
		`${label} updater archive must retain the stable protocol prefix`,
	);
	assert.equal(metadata.patch, undefined, `${label} metadata unexpectedly advertised a patch descriptor`);
	let patchPath;
	if (previousRelease) {
		patchPath = join(
			root,
			`${releasePrefix}-${previousRelease.metadata.hash}.patch`,
		);
		assert.equal(pathExists(patchPath), true, `${label} filename-addressed patch`);
	}
	assert.deepEqual(
		new Set(names.filter((name) => name.endsWith(".tar.zst"))),
		new Set([basename(archivePath)]),
		`${label} full update archive names`,
	);
	assert.deepEqual(
		new Set(names.filter((name) => name.endsWith(".patch"))),
		new Set(previousRelease ? [basename(patchPath)] : []),
		`${label} filename-addressed patch names`,
	);
	if (windowsTestSigner) {
		const verificationRoot = join(temporaryRoot, `signed-artifacts-${label}`);
		const archiveRoot = join(verificationRoot, "payload");
		const installerRoot = join(verificationRoot, "installer");
		try {
			mkdirSync(archiveRoot, { recursive: true });
			mkdirSync(installerRoot, { recursive: true });
			const tarPath = join(verificationRoot, "payload.tar");
			await run(join(devkitRoot, `zig-zstd${executableSuffix}`), ["decompress", "-i", archivePath, "-o", tarPath, "--no-timing"], { label: `decompress signed ${label}` });
			await run(systemTarBinary(), ["-xf", tarPath, "-C", archiveRoot], { label: `extract signed ${label}` });
			rmSync(tarPath);
			const payloadTargets = windowsSigningTargets(archiveRoot);
			assert.ok(payloadTargets.some(path => basename(path) === "uninstall"), `${label}: extensionless bundled uninstaller missing`);
			// Extract only Setup. The adjacent archive can be hundreds of MB.
			// Keep both extracted trees alive until all signatures are checked.
			await run(systemTarBinary(), ["-xf", installerPath, "-C", installerRoot, `${artifactAppName}-Setup.exe`], { label: `unpack signed Setup ${label}` });
			const setupTargets = windowsSigningTargets(installerRoot);
			assert.equal(setupTargets.length, 1, `${label}: expected signed Setup executable`);
			// This build's outputs are immutable until inspection returns. No
			// installer is launched or release published before this entire pass.
			// Exclude unsigned compiler staging outside the packaged app.
			const platformBuildRoot = join(projectRoot, "build", releasePrefix);
			const groups = [{ label: `${label} outer wrapper and Setup`, files: [
				...windowsSigningTargets(join(platformBuildRoot, artifactAppName)),
				join(platformBuildRoot, `${artifactAppName}-Setup.exe`),
			] }];
			if (headlessInstallerPath) {
				groups.push({ label: `${label} configured headless installer`, files: [headlessInstallerPath] });
			}
			groups.push(
				{ label: `${label} update archive`, files: payloadTargets },
				{ label: `${label} installer ZIP`, files: setupTargets },
			);
			windowsTestSigner.verifyGroups(groups);
			if (version === INITIAL_VERSION) {
				if (headlessInstallerPath) windowsTestSigner.verifyTamperRejected(headlessInstallerPath);
				windowsTestSigner.verifyTamperRejected(setupTargets[0]);
			}
		} finally { await removeTreeWithRetry(verificationRoot); }
	}
	return {
		root,
		updatePath,
		checksumPath,
		checksum,
		archivePath,
		patchPath,
		installerPath,
		headlessInstallerPath,
		metadata,
		tarIdentity,
	};
}

async function publishRelease(release, options = {}) {
	// Source-hash patches stay in the same flat folder while the canonical
	// update pointer and checksum are replaced for each build.
	publishLifecycleReleaseFiles(release, serverRoot, options);
	if (lifecycleHost) await lifecycleHost.publishRelease(release, options);
}

async function startReleaseServer() {
	server = createServer((request, response) => {
		let requestUrl;
		let pathname;
		try {
			requestUrl = new URL(request.url || "/", "http://localhost");
			pathname = decodeURIComponent(requestUrl.pathname);
		} catch {
			response.writeHead(400).end();
			return;
		}
		const name = pathname.slice(1);
		if (!name || name !== basename(name)) {
			requests.push({ time: Date.now(), method: request.method, pathname, search: requestUrl.search, status: 404 });
			response.writeHead(404).end();
			return;
		}
		const path = join(serverRoot, name);
		if (!pathExists(path) || !statSync(path).isFile()) {
			requests.push({ time: Date.now(), method: request.method, pathname, search: requestUrl.search, status: 404 });
			response.writeHead(404).end();
			return;
		}
		const size = statSync(path).size;
		requests.push({ time: Date.now(), method: request.method, pathname, search: requestUrl.search, status: 200, bytes: size });
		response.writeHead(200, {
			"content-length": String(size),
			"content-type": name.endsWith(".json")
				? "application/json"
				: "application/octet-stream",
			"cache-control": "no-store",
		});
		if (request.method === "HEAD") {
			response.end();
			return;
		}
		const stream = createReadStream(path);
		stream.once("error", (error) => response.destroy(error));
		stream.pipe(response);
	});
	await new Promise((resolvePromise, reject) => {
		server.once("error", reject);
		server.listen(0, "127.0.0.1", resolvePromise);
	});
	const address = server.address();
	assert.ok(address && typeof address === "object", "release server did not bind");
	return `http://127.0.0.1:${address.port}`;
}

function assertInstalledIdentity(expected, { initialExpanded = false } = {}) {
	const versionPath = platform.versionPath(appBundlePath);
	assert.equal(pathExists(versionPath), true, `installed version metadata missing: ${versionPath}`);
	const actual = readJson(versionPath);
	assert.equal(actual.identifier, identifier);
	assert.equal(actual.channel, CHANNEL);
	assert.equal(actual.version, expected.metadata.version);
	assert.equal(actual.hash, expected.metadata.hash);
	assert.equal(actual.name, artifactAppName, "installed artifact name");
	assert.equal(actual.displayName, appName, "installed display name");
	const recipePath = join(
		channelRoot,
		"self-extraction",
		`${expected.metadata.hash}.recipe.json`,
	);
	const extraction = join(channelRoot, "self-extraction");
	const retained = pathExists(extraction) ? readdirSync(extraction) : [];
	if (initialExpanded) {
		assert.equal(pathExists(recipePath), false, "fresh expanded install invented an archive baseline");
		assert.equal(retained.some(name => name.endsWith(".recipe.json")), false, "fresh expanded install retained an archive recipe");
	} else {
		assert.equal(pathExists(recipePath), true, `updater archive recipe missing: ${recipePath}`);
		assertRecipeMatchesInstalled(recipePath, appBundlePath, expected.tarIdentity);
	}
	assert.equal(
		retained.some((name) => name.endsWith(".tar")),
		false,
		"completed installation retained a full updater tar",
	);
	const manager = platform.uninstallerPath(channelRoot);
	const manifestPath = join(channelRoot, ".electrobun-uninstall.json");
	assert.equal(pathExists(manager), true, `installed uninstaller missing: ${manager}`);
	assert.equal(pathExists(manifestPath), true, `uninstall manifest missing: ${manifestPath}`);
	const manifest = readJson(manifestPath);
	assert.equal(manifest.identifier, identifier);
	assert.equal(manifest.channel, CHANNEL);
	if (platform.uninstallManifestHasVersion) {
		assert.equal(manifest.version, expected.metadata.version);
	}
	if (windowsHeadless) {
		assert.deepEqual(readJson(join(channelRoot, "install.json")).settings,
			{ signingFixture: { version: INITIAL_VERSION } },
			"headless installer defaults must survive ordinary application updates");
	}
	return { actual, recipePath, manager, manifestPath, manifest };
}

function bundledUninstallerPath() {
	return platform.bundledUninstallerPath(appBundlePath);
}

async function simulateV1InstallLayout(release) {
	assert.equal(pathExists(channelRoot), true, "installed v1 stable root is missing");
	const manager = platform.uninstallerPath(channelRoot);
	const manifest = join(channelRoot, ".electrobun-uninstall.json");
	const bundled = bundledUninstallerPath();
	assert.equal(pathExists(bundled), true, `bundled update helper missing: ${bundled}`);
	assert.equal(pathExists(manager), true, `standalone manager missing: ${manager}`);
	assert.equal(pathExists(manifest), true, `uninstall manifest missing: ${manifest}`);
	// Older installations retained the original CI tar rather than a recipe.
	// Exercise conversion using the real release archive, not a re-tar of the
	// installed tree whose headers may already differ from the patch baseline.
	const extraction = join(channelRoot, "self-extraction");
	const legacyTar = join(extraction, `${release.metadata.hash}.tar`);
	await run(join(devkitRoot, `zig-zstd${executableSuffix}`), [
		"decompress", "-i", release.archivePath, "-o", legacyTar, "--no-timing",
	], { label: "prepare legacy retained-tar migration" });
	assert.equal(statSync(legacyTar).size, release.tarIdentity.size);
	rmSync(join(extraction, `${release.metadata.hash}.recipe.json`));
	// Electrobun v1 used the same stable root and updater protocol, but it did not
	// install the standalone v2 manager/manifest pair. Removing those two files
	// exercises the first-v2-runtime launcher bootstrap without inventing a
	// second channel root or any channel-name translation.
	rmSync(manager, { force: true });
	rmSync(manifest, { force: true });
	assert.equal(pathExists(manager), false);
	assert.equal(pathExists(manifest), false);
	console.log(
		`[updater-e2e] simulated v1 stable layout without manager/manifest: ${channelRoot}`,
	);
}

async function installInitialRelease(release) {
	console.log(`[updater-e2e] install v1 with ${platform.name}${windowsHeadless ? " headless" : ""} adapter`);
	if (windowsHeadless) {
		const requestStart = requests.length;
		let result;
		try {
			result = await run(release.headlessInstallerPath, ["--json"], {
				env: profile.environment,
				label: "install signed headless v1",
			});
		} finally {
			// Registration can finish before the installer fails or times out.
			// Retain cleanup state even when no successful result is returned.
			const manifestPath = join(channelRoot, ".electrobun-uninstall.json");
			installed = existsSync(platform.uninstallerPath(channelRoot)) || existsSync(manifestPath);
			try {
				const manifest = readJson(manifestPath);
				if (manifest?.identifier === identifier && manifest.channel === CHANNEL) cleanupManifest = manifest;
			} catch {
				// A missing or partially written manifest must not mask the
				// installer's original error; manager/root cleanup still runs.
			}
		}
		const lines = result.stdout.trim().split(/\r?\n/);
		assert.equal(lines.length, 1, "headless --json must emit exactly one result");
		assert.deepEqual(JSON.parse(lines[0]), {
			schemaVersion: 1, success: true, status: "installed", identifier,
			channel: CHANNEL, version: INITIAL_VERSION, hash: release.metadata.hash,
			userData: channelRoot, appPath: appBundlePath,
			launcherPath: platform.launcherPath(appBundlePath),
			settingsPath: join(channelRoot, "install.json"),
		});
		for (const path of [release.updatePath, release.checksumPath, release.archivePath]) {
			assert.ok(requests.slice(requestStart).some(request => request.pathname === `/${basename(path)}` && request.status === 200),
				`headless installer did not download ${basename(path)}`);
		}
	} else {
		await platform.install(release.installerPath, profile, appName, release);
	}
	await waitFor("installed uninstaller", () => pathExists(platform.uninstallerPath(channelRoot)));
	installed = true;
	cleanupManifest = assertInstalledIdentity(release, { initialExpanded: macosExpanded }).manifest;
	if (macosExpanded) await verifyExpandedBundle(appBundlePath, release, "initial expanded launch");
	verifyInstalledWindowsSignatures(`initial install ${release.metadata.version}`);
	if (windowsHeadless) {
		await waitForOptional(() => recordedEvents().length > 0, 2_000);
		assert.deepEqual(recordedEvents(), [], "headless installation must not launch the application");
	} else if (platform.installerRelaunches) {
		await waitFor(
			"installer-triggered app relaunch",
			() => eventWasRecorded("ignored-installer-relaunch"),
			60_000,
		);
	} else {
		await waitForOptional(
			() => eventWasRecorded("ignored-installer-relaunch"),
			2_000,
		);
	}
}

async function verifyExpandedBundle(app, release, label) {
	const resources = join(app, "Contents", "Resources");
	assert.equal(pathExists(platform.launcherPath(app)), true, `${label}: real launcher missing`);
	assert.equal(pathExists(platform.bundledUninstallerPath(app)), true, `${label}: bundled manager missing`);
	assert.equal(pathExists(join(resources, "metadata.json")), false, `${label}: extractor metadata in expanded bundle`);
	assert.equal(readdirSync(resources).some(name => name.endsWith(".tar.zst")), false, `${label}: embedded payload in expanded bundle`);
	assert.equal(readFileSync(join(resources, "expanded-post-wrap.txt"), "utf8"), `${release.metadata.version}\n`, `${label}: postWrap hook did not finish before signing and archiving`);
	await run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app], { label: `verify signature: ${label}` });
	if (release.bundleSnapshot) assert.deepEqual(snapshotMacosBundle(app), release.bundleSnapshot, `${label}: signed payload changed between build, archive, installation, or launch`);
}

function verifyInstalledWindowsSignatures(label) {
	if (!windowsTestSigner) return;
	windowsTestSigner.verify([
		...windowsSigningTargets(appBundlePath),
		platform.uninstallerPath(channelRoot),
	], label);
}

function launchInstalledApp(targetVersion, activationDetails = {}) {
	const launcher = platform.launcherPath(appBundlePath);
	assert.equal(pathExists(launcher), true, `installed launcher missing: ${launcher}`);
	if (targetVersion) {
		assert.equal(
			RELEASE_VERSIONS.includes(targetVersion),
			true,
			`unsupported activation target: ${targetVersion}`,
		);
		writeSignalJson(updateActivationPath, { runToken: token, targetVersion, ...activationDetails });
	}
	return launch(launcher, [], {
		cwd: dirname(launcher),
		env: profile.environment,
	});
}

async function probeInstalledApp(release) {
	const probeToken = randomBytes(8).toString("hex");
	writeFileSync(identityProbePath, JSON.stringify({ runToken: token, probeToken }));
	try {
		const launcher = launchInstalledApp();
		const event = await waitFor("installed profile probe", () => recordedEvents().find(event =>
			event.event === "installation-probed" && event.details?.probeToken === probeToken));
		assert.equal(event.version, release.metadata.version, "probe must execute the installed release");
		await waitFor("installed profile probe exit", () => {
			try { process.kill(event.pid, 0); return false; }
			catch (error) { if (error?.code === "ESRCH") return true; throw error; }
		}, 30_000);
		if (focus === "install-uninstall") {
			await waitFor("installed profile probe launcher exit", () =>
				launcher.exitCode !== null || launcher.signalCode !== null, 30_000);
			assert.equal(launcher.exitCode, 0, "installed application launcher must exit successfully");
		}
		installationId = lifecycleHost
			? assertLifecycleInstallation(recordedEvents(), installationId)
			: assertLifecycleProfile(recordedEvents(), installationId);
		return installationId;
	} finally { rmSync(identityProbePath, { force: true }); }
}

async function finishManagedRelaunch(sentinelPath) {
	const { pid } = readJson(sentinelPath);
	writeFileSync(managedExitPath, JSON.stringify({ runToken: token, pid }));
	try {
		await waitFor("managed target app exit", () => {
			try { process.kill(pid, 0); return false; }
			catch (error) { if (error?.code === "ESRCH") return true; throw error; }
		}, 30_000);
	} finally { rmSync(managedExitPath, { force: true }); }
}

function lifecycleContext(release, extra = {}) {
	return { installationId: assertLifecycleInstallation(recordedEvents(), installationId),
		events: recordedEvents(), probe: () => probeInstalledApp(release), ...extra };
}

function resultFiles() {
	if (!pathExists(channelRoot)) return [];
	return readdirSync(channelRoot)
		.filter((name) => RESULT_PATTERN.test(name))
		.map((name) => join(channelRoot, name));
}

async function createWindowsBlocker(label, path = join(appBundlePath, "bin")) {
	const blocker = await startWindowsUpdateBlocker({
		path, signalDirectory, label,
		environment: profile.environment, timeoutMs: 2 * timeoutMs + 120_000,
	});
	windowsBlockers.add(blocker);
	return blocker;
}

async function releaseWindowsBlocker(blocker) {
	try { await blocker.release(); }
	finally { windowsBlockers.delete(blocker); }
}

async function waitForWindowsApplyPlan(launcher, target) {
	const plan = await waitFor("one Windows apply plan", () => {
		const paths = readdirSync(channelRoot).filter(name => PLAN_PATTERN.test(name));
		if (!paths.length) return false;
		const path = exactlyOne(paths, "one active Windows apply plan");
		return readJson(join(channelRoot, path));
	});
	assert.equal(plan.schema_version, 2);
	assert.equal(plan.hash, target.metadata.hash);
	assert.equal(plan.parent_pid, launcher.pid, "apply must wait for the fixture's real launcher");
	cleanupTransactionIds.add(plan.transaction_id);
	return plan;
}

async function waitForWindowsApplyHandoff(launcher, target, onPlan = () => {}) {
	const plan = await waitForWindowsApplyPlan(launcher, target);
	// The source fixture has already read activation before publishing a plan.
	// Configure recovery before slow process inspection can consume retry time.
	onPlan(plan);
	const helperPath = join(profile.environment.TEMP, `electrobun-update-${plan.transaction_id}.exe`);
	writeSignalJson(join(signalDirectory, `windows-apply-${plan.transaction_id}.plan.json`), plan);
	const waitingSince = Date.now();
	const captureHandoff = async (label, suffix) => {
		const snapshot = await logWindowsUpdateDiagnostics(label, { force: true });
		writeSignalJson(join(signalDirectory, `windows-apply-${plan.transaction_id}.${suffix}.json`), {
			plan, helperPath, snapshot, capturedAt: new Date().toISOString(), elapsedMs: Date.now() - waitingSince,
			launcher: { pid: launcher.pid, exitCode: launcher.exitCode, signalCode: launcher.signalCode },
		});
	};
	let startupSnapshotTaken = false;
	let helper;
	try {
		helper = await waitFor("native Windows apply helper process", async () => {
			const pids = (await windowsProcessesAtImages([helperPath], profile.environment)).map(entry => entry.pid);
			if (!pids.length) {
				if (!startupSnapshotTaken && Date.now() - waitingSince >= 30_000) {
					startupSnapshotTaken = true;
					// Scheduler diagnostics can be slow. Keep observing the helper so
					// the transient blocker can be released as soon as handoff finishes.
					const pending = captureHandoff("Windows apply handoff startup after 30 seconds", "startup")
						.catch(error => console.error(`[updater-e2e] Could not preserve startup snapshot: ${error.message}`))
						.finally(() => pendingWindowsSnapshots.delete(pending));
					pendingWindowsSnapshots.add(pending);
				}
				return false;
			}
			return exactlyOne(pids, "native apply helper process");
		}, timeoutMs);
	} catch (error) {
		// Capture transport children and Task Scheduler state before the caller
		// releases its blocker or cleanup terminates the original application.
		await captureHandoff("Apply handoff stalled before helper discovery", "handoff");
		throw error;
	}
	try {
		await waitFor("source launcher clean exit before Windows swap", () => launcher.exitCode !== null, timeoutMs);
		assert.equal(launcher.exitCode, 0);
	} catch (error) {
		await captureHandoff("Source launcher did not exit after native handoff", "parent-exit");
		throw error;
	}
	return { plan, helperPid: helper, exitedAt: launcher.lifecycleExitedAt };
}

async function verifyTransientWindowsBlocker(blocker, launcher, source, target, priorResults) {
	try {
		const handoff = await waitForWindowsApplyHandoff(launcher, target);
		// Keep the directory handle through the actual native handoff and parent
		// exit, then release it while the updater is still retrying the rename.
		await new Promise(resolvePromise => setTimeout(resolvePromise, 3_000));
		assert.equal(readJson(platform.versionPath(appBundlePath)).hash, source.metadata.hash);
		assert.equal(resultFiles().some(path => !priorResults.has(path)), false,
			"apply must not succeed or fail while the transient blocker is held");
		writeFileSync(join(signalDirectory, "windows-transient-blocker.json"), JSON.stringify({
			...handoff, blocker: blocker.ready, releasedAt: new Date().toISOString(),
		}));
	} finally { await releaseWindowsBlocker(blocker); }
}

// The standalone manager is outside the application tree. Holding it lets
// both app renames succeed, then prevents the integration step from replacing
// the manager. The separate directory handle gates the swap until the real
// plan has supplied a transaction ID and recovery has been configured.
async function verifyWindowsIntegrationRollback(source, target) {
	const eventStart = recordedEvents().length;
	const gate = await createWindowsBlocker("rollback-directory");
	let manager;
	try {
		manager = await createWindowsBlocker("rollback-manager", platform.uninstallerPath(channelRoot));
		const launcher = launchInstalledApp(target.metadata.version);
		// Release the gate as soon as the activation is armed. A slow process
		// snapshot here could outlast the bounded directory rename retries.
		const plan = await waitForWindowsApplyPlan(launcher, target);
		const transactionId = plan.transaction_id;
		writeSignalJson(updateActivationPath, { runToken: token, targetVersion: target.metadata.version,
			blockedRecovery: { phase: "integrating", transactionId,
				sourceHash: source.metadata.hash, targetHash: target.metadata.hash } });
		const resultPath = join(channelRoot, `.electrobun-update-${transactionId}.result.json`);
		assert.equal(pathExists(resultPath), false, "rollback must not start with a failed directory swap");
		const recoveryStart = recordedEvents().length;
		await releaseWindowsBlocker(gate);
		await verifyHelperShutdown(eventStart, source.metadata.version, target.metadata.hash);
		await waitFor("Windows rollback source launcher exit", () => launcher.exitCode !== null);
		assert.equal(launcher.exitCode, 0);
		await waitFor("Windows integration rollback result", () => pathExists(resultPath), 45_000);
		const result = readJson(resultPath);
		assert.equal(result.transaction_id, transactionId);
		assert.equal(result.success, false);
		assert.equal(result.phase, "integrating");
		assert.equal(result.message, "WindowsManagerCopyFailed");
		assert.equal(result.hash, target.metadata.hash);
		assert.equal(readJson(platform.versionPath(appBundlePath)).hash, source.metadata.hash);
		assert.equal(pathExists(`${appBundlePath}.previous`), false, "rollback must restore the previous tree");
		completedUpdateResults.push(result);
		await releaseWindowsBlocker(manager);

		const restored = await verifyHelperShutdown(recoveryStart, source.metadata.version, undefined, transactionId);
		const recovery = recordedEvents().slice(recoveryStart);
		const launch = exactlyOne(recovery.filter(e => e.event === "launched"), "automatic post-rollback launch");
		assert.equal(launch.pid, restored.pid);
		assert.equal(launch.details.hash, source.metadata.hash);
		const observed = exactlyOne(recovery.filter(e => e.event === "expected-update-failure"), "rollback report");
		assert.equal(observed.details.transactionId, transactionId);
		assert.equal(observed.pid, restored.pid);
		writeSignalJson(join(signalDirectory, "windows-integration-rollback.json"), {
			plan, gate: gate.ready, manager: manager.ready, result, restored,
		});
	} finally {
		await Promise.all([gate, manager].filter(blocker => windowsBlockers.has(blocker)).map(releaseWindowsBlocker));
	}
}

async function verifyWindowsExtraInstance(source, target) {
	const instance = await startWindowsExtraInstance({
		runToken: token, signalDirectory, appBundlePath, sourceHash: source.metadata.hash,
		environment: profile.environment, waitFor,
		spawnInstalled: ({ env }) => {
			const launcher = platform.launcherPath(appBundlePath);
			return launch(launcher, [], { cwd: dirname(launcher), env });
		},
	});
	try {
		const eventStart = recordedEvents().length;
		const launcher = launchInstalledApp(target.metadata.version);
		let expectedFailure;
		const handoff = await waitForWindowsApplyHandoff(launcher, target, plan => {
			expectedFailure = { transactionId: plan.transaction_id, sourceHash: source.metadata.hash, targetHash: target.metadata.hash };
			// Keep an unexpected recovery alive long enough for the process snapshot.
			writeSignalJson(updateActivationPath, { runToken: token, targetVersion: target.metadata.version,
				blockedRecovery: expectedFailure });
		});
		await verifyHelperShutdown(eventStart, source.metadata.version, target.metadata.hash);
		const { transaction_id: transactionId } = handoff.plan;
		const recoveryEventStart = recordedEvents().length;
		const resultPath = join(channelRoot, `.electrobun-update-${transactionId}.result.json`);
		const remaining = 45_000 - (Date.now() - handoff.exitedAt);
		assert.ok(remaining > 0, "extra-instance apply startup exceeded the failure deadline");
		await waitFor("bounded failure with another real installed instance", () => pathExists(resultPath), remaining);
		const result = readJson(resultPath);
		assert.equal(result.success, false);
		assert.equal(result.phase, "swapping");
		assert.match(result.message, /\bAccessDenied\b/);
		assert.equal(readJson(platform.versionPath(appBundlePath)).hash, source.metadata.hash);
		completedUpdateResults.push(result);
		await assertOnlyHeldWindowsInstance({
			instance, helperPid: handoff.helperPid,
			helperPath: join(profile.environment.TEMP, `electrobun-update-${transactionId}.exe`),
			signalDirectory, environment: profile.environment, waitFor, result, recordedEvents, eventStart: recoveryEventStart,
		});
		assert.equal(pathExists(join(channelRoot, "self-extraction", ".electrobun-prepared-update.json")), false,
			"failed apply with an existing instance must retire its prepared pointer");
		assert.equal(pathExists(`${appBundlePath}.prepared-${target.metadata.hash}`), false);
		return expectedFailure;
	} finally { await instance.release(); }
}

async function verifyPersistentWindowsBlocker(source, target, previousFailure) {
	const priorResults = new Set(resultFiles());
	const eventStart = recordedEvents().length;
	const blocker = await createWindowsBlocker("persistent-directory");
	try {
		const launcher = launchInstalledApp(target.metadata.version,
			previousFailure ? { expectedPreviousFailure: previousFailure } : {});
		let recoveryRequestStart;
		const handoff = await waitForWindowsApplyHandoff(launcher, target, plan => {
			recoveryRequestStart = markWindowsRecoveryRequests(requests, `/${basename(target.updatePath)}`);
			writeSignalJson(updateActivationPath, { runToken: token, targetVersion: target.metadata.version,
				blockedRecovery: { transactionId: plan.transaction_id, sourceHash: source.metadata.hash, targetHash: target.metadata.hash } });
		});
		await verifyHelperShutdown(eventStart, source.metadata.version, target.metadata.hash);
		const { transaction_id: transactionId } = handoff.plan;
		const resultPath = join(channelRoot, `.electrobun-update-${transactionId}.result.json`);
		const elapsedBeforeWait = Date.now() - handoff.exitedAt;
		assert.ok(elapsedBeforeWait < 45_000, "Windows helper startup exceeded the bounded-failure deadline");
		await waitFor("bounded Windows sharing failure", () => pathExists(resultPath), 45_000 - elapsedBeforeWait);
		const elapsedMs = Date.now() - handoff.exitedAt;
		assert.ok(elapsedMs < 45_000, `Windows sharing failure took ${elapsedMs}ms; expected less than 45000ms`);
		const result = readJson(resultPath);
		assert.equal(result.success, false);
		assert.equal(result.phase, "swapping");
		assert.match(result.message, /\bAccessDenied\b/);
		assert.equal(result.hash, target.metadata.hash);
		assert.equal(readJson(platform.versionPath(appBundlePath)).hash, source.metadata.hash);
		completedUpdateResults.push(result);
		const recovered = await waitFor("automatic recovery immediately prepares the next update", () =>
			recordedEvents().slice(eventStart).find(event => event.event === "failed-update-reprepared" &&
				event.details?.transactionId === transactionId), 45_000);
		const events = recordedEvents();
		const recoveredLaunchIndex = events.findIndex((event, index) => index >= eventStart &&
			event.event === "launched" && event.pid === recovered.pid);
		assert.notEqual(recoveredLaunchIndex, -1, "the native helper must relaunch the old app");
		assert.equal(events[recoveredLaunchIndex].version, source.metadata.version);
		assertOrderedPhaseEvents(events.slice(recoveredLaunchIndex), [
			{ event: "failed-update-recovery-started", version: source.metadata.version },
			{ event: "download-started", version: source.metadata.version },
			{ event: "download-completed", version: source.metadata.version },
			{ event: "failed-update-reprepared", version: source.metadata.version },
		], "blocked update recovery");
		const expectedFailures = events.slice(eventStart).filter(event => event.event === "expected-update-failure" &&
			event.details?.transactionId === transactionId);
		assert.equal(expectedFailures.length, 1, "the recovered app must report its durable failed update");
		assert.equal(expectedFailures[0].details.transactionId, transactionId);
		assert.equal(events.slice(eventStart).some(event => event.event === "updater-status" &&
			/UpdatePreparationBusy|InstallationBusy|FileNotFound/.test(event.details?.message || "")), false,
			"automatic recovery must not race the previous helper's lock or stale prepared state");
		const prepared = readJson(join(channelRoot, "self-extraction", ".electrobun-prepared-update.json"));
		assert.equal(prepared.hash, target.metadata.hash);
		assert.equal(pathExists(prepared.staging_path), true, "recovery must publish a fresh stage before retry");
		assert.equal(readJson(platform.versionPath(appBundlePath)).hash, source.metadata.hash);
		const requestStart = recoveryRequestStart();
		writeFileSync(join(signalDirectory, "windows-persistent-blocker.json"), JSON.stringify({
			...handoff, blocker: blocker.ready, elapsedMs, result, recovered,
		}));
		await releaseWindowsBlocker(blocker);
		priorResults.add(resultPath);
		writeSignalJson(windowsRetryPath, { runToken: token, transactionId });
		return { requestStart, eventStart: recoveredLaunchIndex, previousResultPaths: priorResults };
	} finally {
		if (windowsBlockers.has(blocker)) await releaseWindowsBlocker(blocker);
	}
}

function rememberUpdateTransactions(roots) {
	for (const root of roots) {
		if (!pathExists(root)) continue;
		for (const name of readdirSync(root)) {
			const match = name.match(PLAN_PATTERN) || name.match(RESULT_PATTERN);
			if (match) cleanupTransactionIds.add(match[1]);
		}
	}
	for (const result of completedUpdateResults) {
		cleanupTransactionIds.add(result.transaction_id);
	}
}

function assertOrderedPhaseEvents(events, expectedEvents, label) {
	let cursor = -1;
	for (const expected of expectedEvents) {
		cursor = events.findIndex(
			(entry, index) =>
				index > cursor &&
				entry.event === expected.event &&
				(expected.version === undefined || entry.version === expected.version) &&
				(expected.status === undefined || entry.details?.status === expected.status) &&
				(expected.verify === undefined || expected.verify(entry)),
		);
		assert.notEqual(
			cursor,
			-1,
			`${label} event is missing or out of order: ${expected.event}${expected.status ? `/${expected.status}` : ""}${expected.version ? ` ${expected.version}` : ""}`,
		);
	}
}

async function verifySuccessfulUpdate({
	fromRelease,
	toRelease,
	relaunchSentinelPath,
	expectedDownloadPath,
	expectedChecksumStatus = 200,
	expectsBaseline = true,
	patchReleases,
	requestStart,
	eventStart,
	previousResultPaths,
}) {
	const sentinel = readJson(relaunchSentinelPath);
	assert.equal(sentinel.runToken, token);
	assert.equal(sentinel.identifier, identifier);
	assert.equal(sentinel.channel, CHANNEL);
	assert.equal(sentinel.version, toRelease.metadata.version);
	assert.equal(sentinel.hash, toRelease.metadata.hash);
	if (liveHelper) await verifyHelperShutdown(eventStart, toRelease.metadata.version);

	const resultPath = exactlyOne(
		resultFiles().filter((path) => !previousResultPaths.has(path)),
		`${toRelease.metadata.version} durable updater result`,
	);
	const result = readJson(resultPath);
	const transactionId = basename(resultPath).match(RESULT_PATTERN)?.[1];
	assert.equal(result.schema_version, 1);
	assert.equal(result.transaction_id, transactionId);
	assert.match(result.transaction_id, /^[0-9a-f]{32}$/);
	completedUpdateResults.push(result);
	cleanupTransactionIds.add(result.transaction_id);
	assert.equal(result.success, true);
	assert.equal(result.phase, "complete");
	assert.equal(result.identifier, identifier);
	assert.equal(result.channel, CHANNEL);
	assert.equal(result.version, toRelease.metadata.version);
	assert.equal(result.hash, toRelease.metadata.hash);
	assert.equal(typeof result.message, "string");
	if (process.platform === "win32") {
		const temporaryHelper = join(
			profile.environment.TEMP,
			`electrobun-update-${result.transaction_id}.exe`,
		);
		await waitFor(
			"deferred native update helper cleanup",
			() => !pathExists(temporaryHelper),
			45_000,
		);
	}

	cleanupManifest = assertInstalledIdentity(toRelease).manifest;
	if (macosExpanded) await verifyExpandedBundle(appBundlePath, toRelease, `updated expanded ${toRelease.metadata.version}`);
	verifyInstalledWindowsSignatures(`updated install ${toRelease.metadata.version}`);
	await platform.verifyInstalled(
		channelRoot,
		appBundlePath,
		cleanupManifest,
		toRelease,
	);
	assert.equal(
		pathExists(join(channelRoot, "self-extraction", `${fromRelease.metadata.hash}.recipe.json`)),
		false,
		"the previous archive recipe survived a committed update",
	);
	for (const stale of [
		"self-extraction.partial",
		"self-extraction.previous",
		"app.partial",
		"app.previous",
		"update.bat",
	]) {
		assert.equal(pathExists(join(channelRoot, stale)), false, `stale update state remains: ${stale}`);
	}
	for (const entry of readdirSync(join(channelRoot, "self-extraction"))) {
		assert.equal(
			entry.endsWith(".patch") || entry.endsWith(".partial"),
			false,
			`stale patch preparation state remains: ${entry}`,
		);
	}

	const phaseRequests = requests.slice(requestStart);
	const updateName = `/${basename(toRelease.updatePath)}`;
	const archiveName = `/${basename(toRelease.archivePath)}`;
	const metadataRequest = phaseRequests.findIndex(
		(request) =>
			request.pathname === updateName &&
			request.status === 200,
	);
	assert.notEqual(metadataRequest, -1, `updater never fetched ${updateName}`);
	const checksumName = `/${basename(toRelease.checksumPath)}`;
	const checksumRequests = phaseRequests
		.map((request, requestIndex) => ({ request, requestIndex }))
		.filter(({ request }) => request.pathname.endsWith("-checksum.json"));
	const expectedChecksumRequests = [{ pathname: checksumName, status: expectedChecksumStatus }];
	if (expectedChecksumStatus === 404) expectedChecksumRequests.push({
		pathname: checksumName.replace(/-checksum\.json$/, `-${toRelease.metadata.hash}-checksum.json`), status: 404,
	});
	assert.deepEqual(checksumRequests.map(({ request }) => ({ pathname: request.pathname, status: request.status })),
		expectedChecksumRequests, "updater must use the canonical checksum, probing the legacy build filename only after 404");
	for (const { requestIndex } of checksumRequests) {
		assert.equal(requestIndex > metadataRequest, true, "checksum must follow validated update metadata");
	}
	assert.equal(
		phaseRequests.some((request) => request.pathname.endsWith("-update-v2.json")),
		false,
		"updater must not probe a duplicate versioned manifest, including on older hosts",
	);
	assert.equal(
		phaseRequests.every(
			(request) => !request.search.toLowerCase().includes("sha256"),
		),
		true,
		"historical updater artifact requests must not add SHA-256 query parameters",
	);
	assert.equal(
		phaseRequests.some((request) => request.pathname.startsWith("/production-")),
		false,
		"stable updater unexpectedly requested a removed production alias",
	);

	assert.equal(patchReleases.length > 0 || !expectsBaseline, true,
		"update verification requires patch edges unless the installed baseline is absent");
	if (!expectsBaseline) {
		assert.equal(expectedDownloadPath, "full");
		assert.equal(phaseRequests.some(request => request.pathname.endsWith(".patch")), false,
			"fresh expanded install must download the full archive without probing patches");
	}
	const patchRequestIndexes = [];
	for (const [index, patchRelease] of patchReleases.entries()) {
		const patchName = `/${basename(patchRelease.patchPath)}`;
		const expectedStatus = expectedDownloadPath === "patch" ? 200 : 404;
		const matchingRequests = phaseRequests
			.map((request, requestIndex) => ({ request, requestIndex }))
			.filter(
				({ request }) =>
					request.pathname === patchName &&
					/^\?cache=[0-9a-f]{32}$/.test(request.search) &&
					request.status === expectedStatus,
			);
		assert.equal(
			matchingRequests.length,
			1,
			`updater must request filename-addressed patch ${patchName} exactly once`,
		);
		const requestIndex = matchingRequests[0].requestIndex;
		assert.equal(
			requestIndex > (patchRequestIndexes.at(-1) ?? checksumRequests.at(-1).requestIndex),
			true,
			`patch request ${index + 1} was out of order: ${patchName}`,
		);
		patchRequestIndexes.push(requestIndex);
	}
	if (expectedDownloadPath === "patch") {
		assert.equal(
			phaseRequests.some((request) => request.pathname.endsWith(".tar.zst")),
			false,
			"multi-hop patch update unexpectedly fetched a full archive",
		);
	} else {
		const archiveRequests = phaseRequests
			.map((request, requestIndex) => ({ request, requestIndex }))
			.filter(({ request }) => request.pathname === archiveName);
		assert.equal(
			archiveRequests.length,
			1,
			`full fallback must request ${archiveName} exactly once`,
		);
		const archiveRequest = archiveRequests[0];
		assert.match(
			archiveRequest.request.search,
			/^\?cache=[0-9a-f]{32}$/,
			"full fallback must keep only the historical cache buster",
		);
		assert.equal(archiveRequest.request.status, 200, "full fallback request status");
		assert.equal(
			archiveRequest.requestIndex > (patchRequestIndexes.at(-1) ?? checksumRequests.at(-1).requestIndex),
			true,
			`full download did not follow the checksum or missing patch request`,
		);
	}

	const phaseEvents = recordedEvents().slice(eventStart);
	const sourceVersion = fromRelease.metadata.version;
	const targetVersion = toRelease.metadata.version;
	const sourceStateEvents =
		sourceVersion === INITIAL_VERSION
			? [
					{ event: "integration-bootstrapped", version: sourceVersion },
					{ event: "user-data-seeded", version: sourceVersion },
				]
			: [{ event: "source-data-preserved", version: sourceVersion }];
	assertOrderedPhaseEvents(
		phaseEvents,
		[
			{ event: "launched", version: sourceVersion },
			...sourceStateEvents,
			{ event: "updater-status", version: sourceVersion, status: "downloading" },
			{
				event: "updater-status",
				version: sourceVersion,
				status: "download-complete",
				verify: (entry) => entry.details?.details?.latestHash === toRelease.metadata.hash,
			},
			{ event: "download-completed", version: sourceVersion },
			...(liveHelper ? [{ event: "source-helper-survived-veto", version: sourceVersion }] : []),
			{ event: "launched", version: targetVersion },
			{ event: "user-data-preserved", version: targetVersion },
			{ event: "update-result-reconciled", version: targetVersion },
			...(liveHelper ? [{ event: "target-helper-ready", version: targetVersion, verify: e => e.pid === sentinel.pid }] : []),
			{ event: "target-relaunched", version: targetVersion },
		],
		`${sourceVersion} -> ${targetVersion}`,
	);
	for (const intermediateRelease of patchReleases.slice(0, -1)) {
		assert.equal(
			phaseEvents.some(
				(entry) =>
					entry.event === "launched" &&
					entry.version === intermediateRelease.metadata.version,
			),
			false,
			`patch chain unexpectedly launched intermediate ${intermediateRelease.metadata.version}`,
		);
	}
	if (backend === "zig") {
		assertOrderedPhaseEvents(phaseEvents, [
			{ event: "download-completed", version: sourceVersion },
			{ event: "before-apply-vetoed", version: sourceVersion, verify: entry =>
				entry.details?.hash === toRelease.metadata.hash && entry.details.quitReady === false
				&& entry.details.updateReady === true && entry.details.plansBefore === entry.details.plansAfter },
			{ event: "apply-handoff-ready", version: sourceVersion, verify: entry =>
				entry.details?.hash === toRelease.metadata.hash && entry.details.quitReady === true },
			{ event: "launched", version: targetVersion },
		], `${sourceVersion} -> ${targetVersion} native quit veto and handoff`);
		const identities = recordedEvents().filter(entry => entry.event === "installation-identity");
		assert.ok(identities.some(entry => entry.version === sourceVersion));
		assert.ok(identities.some(entry => entry.version === targetVersion));
		const id = identities[0]?.details?.installationId;
		assert.match(id, /^[0-9a-f]{32}$/, "native fixture must expose its core-owned installation ID");
		for (const entry of identities) {
			assert.equal(entry.details.installationId, id, "native installed identity changed across updates");
			if (lifecycleHost) assert.equal(entry.details.insightsId, id, "native managed updates and Insights must share identity");
		}
	}

	return { resultPath, result };
}

async function verifyFirstPostV1LaunchBootstrap(release) {
	const manager = platform.uninstallerPath(channelRoot);
	const manifestPath = join(channelRoot, ".electrobun-uninstall.json");
	assert.equal(pathExists(manager), true, "pre-bootstrap manager is missing");
	assert.equal(pathExists(manifestPath), true, "pre-bootstrap manifest is missing");
	rmSync(manager, { force: true });
	rmSync(manifestPath, { force: true });
	assert.equal(pathExists(manager), false);
	assert.equal(pathExists(manifestPath), false);
	writeFileSync(bootstrapVerificationPath, `${token}\n`, "utf8");
	// Let the first target runtime and its outer launcher finish before asking
	// the installed launcher to exercise the first-v2-runtime repair independently.
	await new Promise((resolvePromise) => setTimeout(resolvePromise, 1_000));
	launchInstalledApp();
	await waitFor("first-v2-runtime integration bootstrap", () =>
		eventWasRecorded("target-bootstrap-repaired", PATCH_TARGET_VERSION),
	);
	await waitFor("bootstrapped standalone manager", () =>
		pathExists(manager) && pathExists(manifestPath),
	);
	cleanupManifest = assertInstalledIdentity(release).manifest;
	await platform.verifyInstalled(
		channelRoot,
		appBundlePath,
		cleanupManifest,
		release,
	);
	rmSync(bootstrapVerificationPath, { force: true });
}

async function uninstallAndVerify() {
	const manager = platform.uninstallerPath(channelRoot);
	const launcher = platform.launcherPath(appBundlePath);
	uninstallAttempt = { startedAt: new Date().toISOString(), manager, launcher, command: null };
	assert.equal(pathExists(manager), true, `cannot run missing uninstaller: ${manager}`);
	assert.equal(pathExists(launcher), true, `cannot run missing launcher: ${launcher}`);
	try {
		uninstallAttempt.command = await run(launcher, ["--uninstall", "--quiet", "--delete-data"], {
			cwd: dirname(launcher),
			env: profile.environment,
			label: "delegate app-and-data uninstall through installed launcher",
			timeout: 2 * 60_000,
			// The manager may report an error after its delegating launcher exits.
			echo: true,
		});
	} catch (error) {
		uninstallAttempt.command = error.commandResult ?? null;
		throw error;
	}
	await waitFor("uninstaller cleanup", () => !pathExists(channelRoot), 90_000);
	assert.equal(pathExists(appBundlePath), false, "uninstaller left the installed app bundle");
	assert.equal(pathExists(channelRoot), false, `uninstaller left install state: ${channelRoot}`);
	await platform.verifyUninstalled(
		identifier,
		completedUpdateResults,
		cleanupManifest,
	);
	uninstallVerified = true;
	installed = false;
}

async function bestEffortCleanup() {
	let cleanupFailure;
	rememberUpdateTransactions([channelRoot]);
	for (const blocker of windowsBlockers) {
		try { await releaseWindowsBlocker(blocker); }
		catch (error) { console.error(`[updater-e2e] blocker cleanup warning: ${error.message}`); cleanupFailure ??= error; }
	}
	for (const child of backgroundChildren) {
		try {
			child.kill();
		} catch {}
	}
	if (installed && pathExists(platform.uninstallerPath(channelRoot))) {
		try {
			await run(platform.uninstallerPath(channelRoot), ["--uninstall", "--quiet", "--delete-data"], {
				cwd: temporaryRoot,
				env: profile.environment,
				label: "best-effort fixture uninstall",
				timeout: 90_000,
			});
			await waitFor("best-effort fixture cleanup", () => !pathExists(channelRoot), 45_000);
		} catch (error) {
			console.error(`[updater-e2e] cleanup warning: ${error.message}`);
		}
	}
	try {
		await platform.cleanup(
			identifier,
			[channelRoot],
			[appBundlePath],
			[...cleanupTransactionIds],
			cleanupManifest,
		);
	} catch (error) {
		console.error(`[updater-e2e] platform cleanup warning: ${error.message}`);
		cleanupFailure = error;
	}
	if (server) {
		server.closeAllConnections?.();
		await new Promise((resolvePromise) => server.close(resolvePromise));
	}
	if (lifecycleHost) await lifecycleHost.dispose();
	if (!keepTemporary) {
		assertWithin(temporaryBase, temporaryRoot, "temporary cleanup root");
		await removeTreeWithRetry(temporaryRoot);
	} else {
		console.log(`[updater-e2e] preserved temporary root: ${temporaryRoot}`);
	}
	if (cleanupFailure) throw cleanupFailure;
}

function platformAdapter() {
	const commonProfile = (root, identifierValue) => {
		const home = join(root, "profile");
		mkdirSync(home, { recursive: true });
		return { home, identifier: identifierValue };
	};

	if (process.platform === "win32") {
		return {
			name: "Windows",
			uninstallManifestHasVersion: false,
			installerRelaunches: true,
			updatePlatform: "win",
			updateArch: fixtureTarget.arch,
			isInstaller: (name) => name.endsWith(".zip") && name.includes("Setup"),
			createProfile(root, identifierValue) {
				const value = commonProfile(root, identifierValue);
				const localAppData = resolve(
					process.env.LOCALAPPDATA ||
						join(process.env.USERPROFILE || process.env.HOME || "", "AppData", "Local"),
				);
				const roaming = resolve(
					process.env.APPDATA ||
						join(process.env.USERPROFILE || process.env.HOME || "", "AppData", "Roaming"),
				);
				// Only the installed app and its helpers need the Task Scheduler TEMP.
				// Keep build fixtures and diagnostics in the suite's short workspace temp.
				const temp = resolve(process.env.ELECTROBUN_UPDATER_E2E_WINDOWS_TEMP || process.env.TEMP || process.env.TMP || join(localAppData, "Temp"));
				for (const path of [localAppData, roaming, temp]) {
					assert.equal(resolve(path).length > 3, true, `unsafe Windows profile path: ${path}`);
				}
				return {
					...value,
					dataRoot: localAppData,
					channelRoot: join(localAppData, identifierValue, CHANNEL),
					environment: {
						...process.env,
						LOCALAPPDATA: localAppData,
						APPDATA: roaming,
						TEMP: temp,
						TMP: temp,
						TMPDIR: temp,
						ELECTROBUN_INSTALLER_UI_AUTOCLOSE: "1",
					},
				};
			},
			appBundlePath: (_profileValue, _name, root) => join(root, "app"),
			versionPath: (app) => join(app, "Resources", "version.json"),
			launcherPath: (app) => join(app, "bin", "launcher.exe"),
			bundledUninstallerPath: (app) => join(app, "Resources", "uninstall"),
			uninstallerPath: (root) => join(root, "uninstall.exe"),
			async install(installer, profileValue) {
				const staging = join(temporaryRoot, "windows-installer");
				mkdirSync(staging, { recursive: true });
				await run(systemTarBinary(), ["-xf", installer, "-C", staging], {
					cwd: temporaryRoot,
					label: "unpack Windows installer",
				});
				const setup = exactlyOne(
					listFilesRecursively(staging).filter(
						(path) => basename(path).toLowerCase() === `${artifactAppName}-setup.exe`.toLowerCase(),
					),
					"Windows Setup executable",
				);
				await run(setup, [], {
					cwd: dirname(setup),
					env: profileValue.environment,
					label: "run Windows Setup",
					timeout: 5 * 60_000,
				});
			},
			async verifyInstalled(root, app, manifest, release) {
				assert.equal(manifest.name, appName);
				const registryKey = `HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\${identifier}.${CHANNEL}`;
				const registryValue = async (name) => {
					const { stdout } = await run(
						"reg.exe",
						["query", registryKey, "/v", name, "/reg:64"],
						{ cwd: temporaryRoot, label: `query Windows ${name}` },
					);
					const line = stdout
						.split(/\r?\n/)
						.find((candidate) => new RegExp(`\\s${name}\\s`, "i").test(candidate));
					assert.ok(line, `Windows registry value ${name} is missing`);
					const match = line.match(/\sREG_(?:SZ|EXPAND_SZ)\s+(.+)$/i);
					assert.ok(match, `could not parse Windows registry value ${name}: ${line}`);
					return match[1].trim();
				};
				assert.equal(
					normalized(await registryValue("InstallLocation")),
					normalized(app),
					"Windows InstallLocation did not migrate",
				);
				assert.equal(
					await registryValue("DisplayVersion"),
					release.metadata.version,
					"Windows DisplayVersion was not refreshed",
				);
				const expectedManager = platform.uninstallerPath(root);
				assert.equal(
					await registryValue("UninstallString"),
					`"${expectedManager}" --uninstall`,
					"Windows UninstallString did not migrate",
				);

				const shortcutTargetScript =
					"$shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut($env:UPDATER_LIFECYCLE_E2E_SHORTCUT); [Console]::Out.Write($shortcut.TargetPath)";
				for (const shortcut of [
					manifest.desktop_shortcut,
					manifest.start_menu_shortcut,
				]) {
					assert.equal(pathExists(shortcut), true, `Windows shortcut missing: ${shortcut}`);
					const { stdout } = await run(
						"powershell.exe",
						[
							"-NoProfile",
							"-NonInteractive",
							"-Command",
							shortcutTargetScript,
						],
						{
							cwd: temporaryRoot,
							env: {
								...process.env,
								UPDATER_LIFECYCLE_E2E_SHORTCUT: shortcut,
							},
							label: `resolve Windows shortcut ${basename(shortcut)}`,
						},
					);
					assert.equal(
						normalized(stdout.trim()),
						normalized(platform.launcherPath(app)),
						`Windows shortcut did not migrate: ${shortcut}`,
					);
				}
			},
			async verifyUninstalled(identifierValue, results, manifest) {
				for (const result of results) {
					const task = `ApplicationUpdate_${result.transaction_id.slice(0, 24)}`;
					assert.notEqual(
						await runStatus("schtasks.exe", ["/query", "/tn", task]),
						0,
						`scheduled updater task survived uninstall: ${task}`,
					);
				}
				const registryKey = `HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\${identifierValue}.${CHANNEL}`;
				assert.notEqual(
					await runStatus("reg.exe", ["query", registryKey, "/reg:64"]),
					0,
					`uninstall registry key survived cleanup: ${registryKey}`,
				);
				for (const shortcut of [
					manifest?.desktop_shortcut,
					manifest?.start_menu_shortcut,
				]) {
					if (shortcut) {
						assert.equal(pathExists(shortcut), false, `shortcut survived uninstall: ${shortcut}`);
					}
				}
			},
			async cleanup(identifierValue, roots, apps, transactionIds, manifest) {
				const registryKey = `HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\${identifierValue}.${CHANNEL}`;
				const expectedApps = roots.map((root) => join(root, "app"));
				assert.deepEqual(
					new Set(apps.map(normalized)),
					new Set(expectedApps.map(normalized)),
					"Windows cleanup app identities",
				);
				const stopExactProcesses =
					"$root = [IO.Path]::GetFullPath($env:UPDATER_LIFECYCLE_E2E_APP_ROOT).TrimEnd('\\') + '\\'; " +
					"Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath -and [IO.Path]::GetFullPath($_.ExecutablePath).StartsWith($root, [StringComparison]::OrdinalIgnoreCase) } | " +
					"ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }";
				for (const app of apps) {
					await runStatus(
						"powershell.exe",
						["-NoProfile", "-NonInteractive", "-Command", stopExactProcesses],
						{
							env: {
								...process.env,
								UPDATER_LIFECYCLE_E2E_APP_ROOT: app,
							},
							timeout: 30_000,
						},
					);
				}
				await runStatus("reg.exe", ["delete", registryKey, "/f", "/reg:64"]);
				for (const transactionId of transactionIds) {
					assert.match(transactionId, /^[0-9a-f]{32}$/);
					const task = `ApplicationUpdate_${transactionId.slice(0, 24)}`;
					await runStatus("schtasks.exe", ["/end", "/tn", task]);
					await runStatus("schtasks.exe", ["/delete", "/tn", task, "/f"]);
				}
				const expectedRoot = join(
					resolve(process.env.LOCALAPPDATA || join(process.env.USERPROFILE || "", "AppData", "Local")),
					identifierValue,
					CHANNEL,
				);
				assert.deepEqual(
					new Set(roots.map(normalized)),
					new Set([normalized(expectedRoot)]),
					"Windows cleanup root identities",
				);
				if (manifest) {
					const expectedShortcutName = `${appName}.lnk`;
					for (const shortcut of [
						manifest.desktop_shortcut,
						manifest.start_menu_shortcut,
					]) {
						assert.equal(typeof shortcut, "string", "recorded shortcut path");
						assert.equal(
							basename(shortcut),
							expectedShortcutName,
							"refusing to clean an unexpected shortcut",
						);
						rmSync(shortcut, { force: true });
					}
				}
				for (const root of roots) {
					await removeTreeWithRetry(root);
				}
				const identifierRoot = dirname(expectedRoot);
				assert.equal(basename(identifierRoot), identifierValue);
				await removeTreeWithRetry(identifierRoot);
				const roamingIdentifierRoot = join(
					resolve(process.env.APPDATA || join(process.env.USERPROFILE || "", "AppData", "Roaming")),
					identifierValue,
				);
				assert.equal(basename(roamingIdentifierRoot), identifierValue);
				await removeTreeWithRetry(roamingIdentifierRoot);
			},
		};
	}

	if (process.platform === "darwin") {
		return {
			name: "macOS",
			uninstallManifestHasVersion: true,
			installerRelaunches: true,
			updatePlatform: "macos",
			updateArch: fixtureTarget.arch,
			isInstaller: (name) => name.endsWith(".dmg"),
			createProfile(_root, identifierValue) {
				const home = resolve(homedir());
				const dataRoot = join(home, "Library", "Application Support");
				assert.equal(home.length > 1, true, `unsafe macOS home path: ${home}`);
				return {
					home,
					identifier: identifierValue,
					dataRoot,
					channelRoot: join(
						dataRoot,
						identifierValue,
						CHANNEL,
					),
					environment: {
						...process.env,
						HOME: home,
						ELECTROBUN_INSTALLER_UI_AUTOCLOSE: "1",
					},
				};
			},
			appBundlePath: (_profileValue, name) =>
				join(temporaryRoot, "Applications", `${name}.app`),
			versionPath: (app) => join(app, "Contents", "Resources", "version.json"),
			launcherPath: (app) => join(app, "Contents", "MacOS", "launcher"),
			bundledUninstallerPath: (app) =>
				join(app, "Contents", "Resources", "uninstall"),
			uninstallerPath: (root) => join(root, "uninstall"),
			async install(installer, profileValue, name, release) {
				const mount = join(temporaryRoot, "dmg-mount");
				mkdirSync(mount, { recursive: true });
				await run("hdiutil", ["attach", "-nobrowse", "-readonly", "-mountpoint", mount, installer], {
					cwd: temporaryRoot,
					label: "mount macOS installer image",
				});
				try {
					const sourceApp = exactlyOne(
						readdirSync(mount)
							.filter((entry) => entry.endsWith(".app"))
							.map((entry) => join(mount, entry)),
						"macOS installer app",
					);
					mkdirSync(dirname(appBundlePath), { recursive: true });
					await run("ditto", [sourceApp, appBundlePath], {
						cwd: temporaryRoot,
						label: "copy macOS installer app",
					});
				} finally {
					await run("hdiutil", ["detach", mount], {
						cwd: temporaryRoot,
						label: "detach macOS installer image",
					});
				}
				if (macosExpanded) await verifyExpandedBundle(appBundlePath, release, "expanded DMG installation before launch");
				const installerExecutable = join(appBundlePath, "Contents", "MacOS", "launcher");
				await run(installerExecutable, [], {
					cwd: dirname(installerExecutable),
					env: profileValue.environment,
					label: "run macOS installer app",
					timeout: 5 * 60_000,
				});
			},
			async verifyInstalled(_root, app, manifest, release) {
				assert.equal(manifest.name, appName);
				assert.equal(manifest.version, release.metadata.version);
				assert.equal(
					normalized(manifest.app_bundle_path),
					normalized(app),
					"macOS uninstall manifest did not retain the installed bundle identity",
				);
			},
			async verifyUninstalled(identifierValue) {
				for (const category of ["Caches", "Logs"]) {
					const identifierRoot = join(
						resolve(homedir()),
						"Library",
						category,
						identifierValue,
					);
					const path = join(identifierRoot, CHANNEL);
					assert.equal(pathExists(path), false, `macOS data survived uninstall: ${path}`);
				}
			},
			async cleanup(identifierValue, roots, apps) {
				for (const app of new Set(apps.map(normalized))) {
					assertWithin(temporaryRoot, app, "macOS cleanup app");
					await removeTreeWithRetry(app);
				}
				const identifierRoot = join(
					resolve(homedir()),
					"Library",
					"Application Support",
					identifierValue,
				);
				const expectedRoots = [join(identifierRoot, CHANNEL)];
				assert.deepEqual(
					new Set(roots.map(normalized)),
					new Set(expectedRoots.map(normalized)),
					"macOS cleanup root identities",
				);
				for (const category of ["Application Support", "Caches", "Logs"]) {
					const categoryIdentifierRoot = join(
						resolve(homedir()),
						"Library",
						category,
						identifierValue,
					);
					assert.equal(basename(categoryIdentifierRoot), identifierValue);
					await removeTreeWithRetry(categoryIdentifierRoot);
				}
			},
		};
	}

	if (process.platform === "linux") {
		return {
			name: "Linux",
			uninstallManifestHasVersion: true,
			installerRelaunches: true,
			updatePlatform: "linux",
			updateArch: fixtureTarget.arch,
			isInstaller: (name) => name.endsWith("-Setup.tar.gz"),
			createProfile(root, identifierValue) {
				const value = commonProfile(root, identifierValue);
				const data = join(value.home, ".local", "share");
				const config = join(value.home, ".config");
				const cache = join(value.home, ".cache");
				const state = join(value.home, ".local", "state");
				const desktop = join(value.home, "Desktop");
				for (const path of [data, config, cache, state, desktop]) mkdirSync(path, { recursive: true });
				return {
					...value,
					dataRoot: data,
					cacheRoot: cache,
					stateRoot: state,
					channelRoot: join(data, identifierValue, CHANNEL),
					environment: {
						...process.env,
						HOME: value.home,
						XDG_DATA_HOME: data,
						XDG_CONFIG_HOME: config,
						XDG_CACHE_HOME: cache,
						XDG_STATE_HOME: state,
						ELECTROBUN_INSTALLER_UI_AUTOCLOSE: "1",
					},
				};
			},
			appBundlePath: (_profileValue, _name, root) => join(root, "app"),
			versionPath: (app) => join(app, "Resources", "version.json"),
			launcherPath: (app) => join(app, "bin", "launcher"),
			bundledUninstallerPath: (app) => join(app, "Resources", "uninstall"),
			uninstallerPath: (root) => join(root, "uninstall"),
			async install(installer, profileValue) {
				const staging = join(temporaryRoot, "linux-installer");
				mkdirSync(staging, { recursive: true });
				await run(systemTarBinary(), ["-xzf", installer, "-C", staging], {
					cwd: temporaryRoot,
					label: "unpack Linux installer",
				});
				const executable = join(staging, "installer");
				chmodSync(executable, 0o755);
				await run(executable, [], {
					cwd: staging,
					env: profileValue.environment,
					label: "run Linux installer",
					timeout: 5 * 60_000,
				});
			},
			async verifyInstalled(_root, app, manifest, release) {
				assert.equal(manifest.name, appName);
				assert.equal(manifest.version, release.metadata.version);
				const launcher = platform.launcherPath(app);
				for (const entry of [manifest.application_entry, manifest.desktop_entry]) {
					assert.equal(typeof entry, "string", "Linux desktop integration path");
					assert.equal(pathExists(entry), true, `Linux desktop integration missing: ${entry}`);
					assert.equal(
						readFileSync(entry, "utf8").includes(launcher),
						true,
						`Linux desktop integration did not migrate to ${launcher}: ${entry}`,
					);
				}
			},
			async verifyUninstalled(identifierValue, _result, manifest) {
				for (const entry of [manifest?.application_entry, manifest?.desktop_entry]) {
					if (entry) {
						assert.equal(pathExists(entry), false, `desktop integration survived uninstall: ${entry}`);
					}
				}
				for (const base of [profile.dataRoot, profile.cacheRoot, profile.stateRoot]) {
					const identifierRoot = join(base, identifierValue);
					const path = join(identifierRoot, CHANNEL);
					assert.equal(pathExists(path), false, `Linux data survived uninstall: ${path}`);
				}
				assert.equal(
					pathExists(expectedBrowserProfileRoot),
					false,
					`Linux browser profile survived uninstall: ${expectedBrowserProfileRoot}`,
				);
			},
			async cleanup(_identifierValue, roots) {
				for (const root of roots) {
					assertWithin(temporaryRoot, root, "Linux cleanup root");
					await removeTreeWithRetry(root);
				}
			},
		};
	}

	throw new Error(`updater lifecycle E2E is unsupported on ${process.platform}`);
}

async function main() {
	console.log(`[updater-e2e] platform=${platform.name} backend=${backend} focus=${focus}${windowsHeadless ? " installer=headless" : ""}${macosExpanded ? " bundle=expanded signing=ad-hoc" : ""}`);
	console.log(`[updater-e2e] devkit target=${fixtureTarget.os}-${fixtureTarget.arch}; runner=${process.arch}`);
	if (runtimeControl.runtimeVersion) console.log(`[updater-e2e] application runtime=${backend}@${runtimeControl.runtimeVersion}`);
	console.log(`[updater-e2e] isolated root=${temporaryRoot}`);
	await prepareHutch();
	if (windowsSigning) {
		windowsTestSigner = createWindowsTestSigner(temporaryRoot);
		console.log(`[updater-e2e] temporary signing identity=${windowsTestSigner.thumbprint}`);
	}
	lifecycleHost = await loadLifecycleHost(process.env.ELECTROBUN_UPDATER_E2E_HOST_ADAPTER, {
		identifier, appName, channel: CHANNEL, temporaryRoot,
		target: { os: platform.updatePlatform, arch: platform.updateArch },
		recordRequest: entry => requests.push(entry),
	});
	const baseUrl = lifecycleHost?.baseUrl ?? await startReleaseServer();
	const v1 = await buildRelease(INITIAL_VERSION, baseUrl, "v1");
	if (windowsHeadless && focus !== "build") {
		// Headless installers fetch the latest release. Install v1 while it is
		// latest, before publishing later versions for the shared updater tests.
		await publishRelease(v1);
		await installInitialRelease(v1);
	}
	let v2;
	let v3;
	if (focus === "build" || focus === "update" || focus === "full") {
		if (!windowsHeadless || focus === "build") await publishRelease(v1);
		v2 = await buildRelease(INTERMEDIATE_VERSION, baseUrl, "v2", v1);
		assert.notEqual(v1.metadata.hash, v2.metadata.hash, "v1 and v2 produced the same hash");
		await publishRelease(v2);
		v3 = await buildRelease(PATCH_TARGET_VERSION, baseUrl, "v3", v2);
		assert.notEqual(v2.metadata.hash, v3.metadata.hash, "v2 and v3 produced the same hash");
		assert.notEqual(v1.metadata.hash, v3.metadata.hash, "v1 and v3 produced the same hash");
		await publishRelease(v3);
		// A server may still hold this obsolete URL from an earlier publication.
		// The current updater must ignore it even when it describes an old build.
		writeFileSync(
			join(serverRoot, basename(v1.updatePath).replace(/-update\.json$/, "-update-v2.json")),
			JSON.stringify(v1.metadata),
		);
		for (const release of [v2, v3]) {
			assert.equal(
				pathExists(join(serverRoot, basename(release.patchPath))),
				true,
				`historical patch was not retained after publishing v3: ${basename(release.patchPath)}`,
			);
		}
	}
	if (focus === "build") {
		const v4 = await buildRelease(FALLBACK_TARGET_VERSION, baseUrl, "v4", v3);
		assert.notEqual(v3.metadata.hash, v4.metadata.hash, "v3 and v4 produced the same hash");
		await publishRelease(v4, updatePlan.publishFinal);
		assert.equal(
			pathExists(join(serverRoot, basename(v4.patchPath))),
			macosExpanded,
			"v4 patch publication must match the selected update path",
		);
		return;
	}

	if (!windowsHeadless) await installInitialRelease(v1);
	if (lifecycleHost || focus === "install-uninstall") {
		await probeInstalledApp(v1);
		if (lifecycleHost) await lifecycleHost.afterInstall?.(lifecycleContext(v1, { release: v1 }));
	}
	if (focus === "install") return;
	if (focus === "uninstall" || focus === "install-uninstall") {
		if (lifecycleHost) await lifecycleHost.beforeUninstall?.(lifecycleContext(v1));
		await uninstallAndVerify();
		if (lifecycleHost) await lifecycleHost.afterUninstall?.(lifecycleContext(v1));
		return;
	}

	if (v1CompatibilitySimulationEnabled) await simulateV1InstallLayout(v1);
	const firstRequestStart = requests.length;
	const firstEventStart = recordedEvents().length;
	const firstPriorResults = new Set(resultFiles());
	const transientBlocker = windowsBlockerCoverage ? await createWindowsBlocker("transient-directory") : null;
	const firstLauncher = launchInstalledApp(PATCH_TARGET_VERSION);
	if (transientBlocker) await verifyTransientWindowsBlocker(transientBlocker, firstLauncher, v1, v3, firstPriorResults);
	if (liveHelper) await verifyHelperShutdown(firstEventStart, INITIAL_VERSION, v3.metadata.hash);
	await waitFor("v3 relaunch sentinel", () => pathExists(patchRelaunchSentinelPath), relaunchTimeoutMs);
	await waitFor("first durable updater result", () =>
		resultFiles().some((path) => !firstPriorResults.has(path)),
	);
	await verifySuccessfulUpdate({
		fromRelease: v1,
		toRelease: v3,
		relaunchSentinelPath: patchRelaunchSentinelPath,
		...updatePlan.first,
		patchReleases: macosExpanded ? [] : [v2, v3],
		requestStart: firstRequestStart,
		eventStart: firstEventStart,
		previousResultPaths: firstPriorResults,
	});
	if (lifecycleHost) {
		try { await lifecycleHost.afterUpdate?.(lifecycleContext(v3, { fromRelease: v1, toRelease: v3 })); }
		finally { await finishManagedRelaunch(patchRelaunchSentinelPath); }
	}
	await verifyFirstPostV1LaunchBootstrap(v3);

	const v4 = await buildRelease(FALLBACK_TARGET_VERSION, baseUrl, "v4", v3);
	assert.notEqual(v3.metadata.hash, v4.metadata.hash, "v3 and v4 produced the same hash");
	assert.notEqual(v2.metadata.hash, v4.metadata.hash, "v2 and v4 produced the same hash");
	assert.notEqual(v1.metadata.hash, v4.metadata.hash, "v1 and v4 produced the same hash");
	// Ordinary mode retains legacy-host fallback coverage. Expanded mode must
	// prove the first full download established an exact baseline for a delta.
	await publishRelease(v4, updatePlan.publishFinal);
	if (!macosExpanded) assert.deepEqual(
		readJson(join(serverRoot, basename(v4.updatePath))).artifact,
		{ file: v4.metadata.artifact.file },
		"v4 must preserve the legacy canonical artifact metadata",
	);
	assert.equal(pathExists(join(serverRoot, basename(v4.checksumPath))), macosExpanded,
		"v4 checksum publication must match the selected update path");
	assert.equal(
		pathExists(join(serverRoot, basename(v4.patchPath))),
		macosExpanded,
		"v4 patch publication must match the selected update path",
	);
	for (const release of [v2, v3]) {
		assert.equal(
			pathExists(join(serverRoot, basename(release.patchPath))),
			true,
			`publishing v4 discarded historical patch: ${basename(release.patchPath)}`,
		);
	}
	let secondRequestStart = requests.length;
	let secondEventStart = recordedEvents().length;
	let secondPriorResults = new Set(resultFiles());
	if (windowsBlockerCoverage) {
		await verifyWindowsIntegrationRollback(v3, v4);
		const extraInstanceFailure = await verifyWindowsExtraInstance(v3, v4);
		const recovered = await verifyPersistentWindowsBlocker(v3, v4, extraInstanceFailure);
		secondRequestStart = recovered.requestStart;
		secondEventStart = recovered.eventStart;
		secondPriorResults = recovered.previousResultPaths;
	} else launchInstalledApp(FALLBACK_TARGET_VERSION);
	if (liveHelper) await verifyHelperShutdown(secondEventStart, PATCH_TARGET_VERSION, v4.metadata.hash);
	await waitFor("v4 relaunch sentinel", () => pathExists(fallbackRelaunchSentinelPath), relaunchTimeoutMs);
	await waitFor("second durable updater result", () =>
		resultFiles().some((path) => !secondPriorResults.has(path)),
	);
	await verifySuccessfulUpdate({
		fromRelease: v3,
		toRelease: v4,
		relaunchSentinelPath: fallbackRelaunchSentinelPath,
		...updatePlan.second,
		patchReleases: [v4],
		requestStart: secondRequestStart,
		eventStart: secondEventStart,
		previousResultPaths: secondPriorResults,
	});
	if (lifecycleHost) {
		try { await lifecycleHost.afterUpdate?.(lifecycleContext(v4, { fromRelease: v3, toRelease: v4 })); }
		finally { await finishManagedRelaunch(fallbackRelaunchSentinelPath); }
	}
	if (focus === "update") return;
	if (lifecycleHost) await lifecycleHost.beforeUninstall?.(lifecycleContext(v4));
	await uninstallAndVerify();
	if (lifecycleHost) await lifecycleHost.afterUninstall?.(lifecycleContext(v4));
}

let failure;
try {
	await main();
	console.log(
		`[updater-e2e] PASS ${platform.name} ${focus}${windowsSigning ? " with Authenticode verification" : ""}${windowsHeadless ? " after headless installation" : ""}${macosExpanded ? " with ad-hoc signed expanded bundles" : ""}${uninstallVerified ? " with cleanup" : ""}`,
	);
} catch (error) {
	failure = error;
	// Finish background snapshot writes before copying the failure artifacts.
	await Promise.allSettled(pendingWindowsSnapshots);
	const uninstallSnapshot = uninstallAttempt && !uninstallVerified ? {
		capturedAt: new Date().toISOString(),
		attempt: uninstallAttempt,
		expectedManifest: cleanupManifest,
		tree: snapshotLifecycleTree(channelRoot),
	} : null;
	const windowsSnapshot = await logWindowsUpdateDiagnostics("Failure before cleanup", { force: true });
	console.error(`[updater-e2e] FAIL: ${error.stack || error}`);
	console.error(`[updater-e2e] Artifact requests:\n${JSON.stringify(requests, null, 2)}`);
	// Cleanup removes the fixture tree. Preserve bounded diagnostics separately
	// so CI can explain a preparation or relaunch failure after uninstalling it.
	if (existsSync(signalDirectory)) {
		try {
			const diagnosticsRoot = mkdtempSync(join(temporaryBase, "updater-lifecycle-e2e-diagnostics-"));
			cpSync(signalDirectory, join(diagnosticsRoot, "signals"), { recursive: true });
			writeFileSync(join(diagnosticsRoot, "artifact-requests.json"), `${JSON.stringify(requests, null, 2)}\n`);
			if (windowsSnapshot) writeSignalJson(join(diagnosticsRoot, "windows-update-snapshot.json"), windowsSnapshot);
			if (uninstallSnapshot) {
				writeFileSync(join(diagnosticsRoot, "uninstall-snapshot.json"), `${JSON.stringify({ ...uninstallSnapshot, windows: windowsSnapshot }, null, 2)}\n`);
				console.error(`[updater-e2e] Uninstall snapshot:\n${JSON.stringify(uninstallSnapshot, null, 2)}`);
			}
			const artifactSources = pathExists(releaseRoot)
				? readdirSync(releaseRoot).map((label) => [join(releaseRoot, label), `releases/${label}`])
				: [];
			artifactSources.push([join(channelRoot, "self-extraction"), "self-extraction"]);
			let remainingDiagnosticBytes = 64 * 1024 * 1024;
			for (const [source, label] of artifactSources) {
				if (!pathExists(source)) continue;
				for (const name of readdirSync(source)) {
					if (!name.endsWith(".patch") && !name.endsWith(".json")) continue;
					const path = join(source, name);
					const stat = lstatSync(path);
					if (!stat.isFile() || stat.size > remainingDiagnosticBytes) continue;
					const destination = join(diagnosticsRoot, label);
					mkdirSync(destination, { recursive: true });
					copyFileSync(path, join(destination, name));
					remainingDiagnosticBytes -= stat.size;
				}
			}
			// Keep the native manager's result before uninstall removes the app.
			for (const path of resultFiles()) {
				copyFileSync(path, join(diagnosticsRoot, "signals", basename(path)));
				console.error(`[updater-e2e] Native update result: ${readFileSync(path, "utf8")}`);
			}
			if (existsSync(eventLogPath)) {
				console.error(`[updater-e2e] Fixture events:\n${readFileSync(eventLogPath, "utf8")}`);
			}
			console.error(`[updater-e2e] Failure signals: ${diagnosticsRoot}`);
		} catch (diagnosticError) {
			console.error(`[updater-e2e] Could not preserve failure signals: ${diagnosticError}`);
		}
	}
} finally {
	try {
		// Success must not delay blocker release, but snapshots must finish before
		// cleanup removes their signal directory and terminates fixture processes.
		await Promise.allSettled(pendingWindowsSnapshots);
		await bestEffortCleanup();
	} catch (cleanupError) {
		if (failure) {
			console.error(`[updater-e2e] cleanup failed: ${cleanupError.stack || cleanupError}`);
		} else {
			failure = cleanupError;
		}
	} finally {
		// Keeping test artifacts never keeps a trusted certificate. Cleanup also
		// runs when uninstall or filesystem cleanup has failed.
		try {
			windowsTestSigner?.dispose();
		} catch (signingCleanupError) {
			console.error(`[updater-e2e] signing cleanup failed: ${signingCleanupError.stack || signingCleanupError}`);
			failure ||= signingCleanupError;
		}
	}
}

if (failure) throw failure;
