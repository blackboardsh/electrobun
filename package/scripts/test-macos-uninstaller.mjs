#!/usr/bin/env node

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
	chmodSync,
	copyFileSync,
	existsSync,
	lstatSync,
	mkdirSync,
	mkdtempSync,
	readdirSync,
	readFileSync,
	realpathSync,
	renameSync,
	rmSync,
	statSync,
	symlinkSync,
	writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { assertRecipeMatchesInstalled } from "./archive-recipe-test-utils.mjs";

if (process.platform !== "darwin") {
	console.log("macOS uninstaller integration: skipped on non-macOS host");
	process.exit(0);
}

const packageRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const extractorRoot = join(packageRoot, "src", "extractor");
const zig = process.env.ELECTROBUN_ZIG ?? join(packageRoot, "vendors", "zig", "zig");
const temporaryRoot = realpathSync(
	mkdtempSync(join(tmpdir(), "electrobun-macos-uninstaller-e2e-")),
);

const identifier = "com.example.uninstaller-e2e";
const unrelatedIdentifier = "com.example.unrelated";
const channel = "stable";
const siblingChannel = "canary";
const name = "Uninstaller E2E App";
const version = "9.8.7";

const run = (command, args, options = {}) => {
	const result = spawnSync(command, args, {
		encoding: "utf8",
		maxBuffer: 16 * 1024 * 1024,
		timeout: 120_000,
		...options,
	});
	if (result.error || result.status !== 0) {
		throw new Error(
			`${command} ${args.join(" ")} failed (${result.status ?? result.signal}):\n${result.stdout ?? ""}\n${result.stderr ?? ""}`,
			{ cause: result.error },
		);
	}
	return result;
};

const runExpectingFailure = (command, args, options = {}) => {
	const result = spawnSync(command, args, {
		encoding: "utf8",
		maxBuffer: 16 * 1024 * 1024,
		timeout: 30_000,
		...options,
	});
	if (result.error) throw result.error;
	assert.equal(result.signal, null, `${command} was terminated by ${result.signal}`);
	assert.notEqual(
		result.status,
		0,
		`${command} ${args.join(" ")} unexpectedly succeeded`,
	);
	return result;
};

const pathNodeExists = (path) => {
	try {
		lstatSync(path);
		return true;
	} catch (error) {
		if (error?.code === "ENOENT") return false;
		throw error;
	}
};

const assertExists = (path, message = `${path} should exist`) => {
	assert.equal(existsSync(path), true, message);
};

const assertNodeMissing = (path, message = `${path} should not exist`) => {
	assert.equal(pathNodeExists(path), false, message);
};

const writeSentinel = (path, contents) => {
	mkdirSync(dirname(path), { recursive: true });
	writeFileSync(path, contents);
};

const sha256File = (path) =>
	createHash("sha256").update(readFileSync(path)).digest("hex");

const makeFixtureDirectoriesWritable = (path) => {
	chmodSync(path, 0o755);
	for (const entry of readdirSync(path, { withFileTypes: true })) {
		if (entry.isDirectory()) makeFixtureDirectoriesWritable(join(path, entry.name));
	}
};

const appPathToken = ({ app, channel, identifier, installNonce }) =>
	createHash("sha256")
		.update(installNonce)
		.update("\0")
		.update(identifier)
		.update("\0")
		.update(channel)
		.update("\0")
		.update(app)
		.update("\0")
		.digest("hex");

const requireSystemZstd = () => {
	const command = process.env.ELECTROBUN_ZSTD ?? "zstd";
	const probe = spawnSync(command, ["--version"], { encoding: "utf8" });
	if (probe.error?.code === "ENOENT") {
		throw new Error(
			"macOS initial-install integration requires the system zstd command; install zstd or set ELECTROBUN_ZSTD",
		);
	}
	if (probe.error || probe.status !== 0) {
		throw new Error(
			`could not run ${command} --version (${probe.status ?? probe.signal}):\n${probe.stdout ?? ""}\n${probe.stderr ?? ""}`,
			{ cause: probe.error },
		);
	}
	return command;
};

const waitForFile = (path, timeoutMs = 2_000) => {
	const deadline = Date.now() + timeoutMs;
	const waitBuffer = new Int32Array(new SharedArrayBuffer(4));
	while (!existsSync(path) && Date.now() < deadline) {
		Atomics.wait(waitBuffer, 0, 0, 20);
	}
	assertExists(path, `${path} was not created within ${timeoutMs}ms`);
};

const createAppBundle = (path, appIdentifier = identifier) => {
	const resources = join(path, "Contents", "Resources");
	mkdirSync(resources, { recursive: true });
	writeFileSync(
		join(resources, "version.json"),
		`${JSON.stringify({
			channel,
			identifier: appIdentifier,
			name,
			version,
		})}\n`,
	);
	writeFileSync(join(resources, "app.keep"), "installed application\n");
};

const createFixture = (
	extractor,
	label,
	{ symlinkCacheIdentifier = false } = {},
) => {
	const root = join(temporaryRoot, `${label} fixture`);
	const home = join(root, "home directory with spaces");
	const applicationSupport = join(home, "Library", "Application Support");
	const caches = join(home, "Library", "Caches");
	const logs = join(home, "Library", "Logs");
	const dataRoot = join(applicationSupport, identifier, channel);
	const cacheIdentifierRoot = join(caches, identifier);
	const cacheRoot = join(caches, identifier, channel);
	const logsRoot = join(logs, identifier, channel);
	const manager = join(dataRoot, "uninstall");
	const manifest = join(dataRoot, ".electrobun-uninstall.json");
	const selfExtraction = join(dataRoot, "self-extraction");
	const app = join(root, "Applications", `${name}.app`);

	mkdirSync(selfExtraction, { recursive: true });
	mkdirSync(logsRoot, { recursive: true });
	createAppBundle(app);
	copyFileSync(extractor, manager);
	chmodSync(manager, 0o755);

	const dataSentinel = join(dataRoot, "application-data.keep");
	const cacheSentinel = join(cacheRoot, "application-cache.keep");
	const logsSentinel = join(logsRoot, "application.log");
	const selfExtractionSentinel = join(selfExtraction, "archive.keep");
	const siblingDataSentinel = join(
		applicationSupport,
		identifier,
		siblingChannel,
		"sibling-data.keep",
	);
	const siblingCacheSentinel = join(
		caches,
		identifier,
		siblingChannel,
		"sibling-cache.keep",
	);
	const siblingLogsSentinel = join(
		logs,
		identifier,
		siblingChannel,
		"sibling.log",
	);
	const unrelatedDataSentinel = join(
		applicationSupport,
		unrelatedIdentifier,
		channel,
		"unrelated-data.keep",
	);
	const unrelatedDocument = join(home, "Documents", "unrelated document.keep");
	const outsideCacheTarget = join(root, "outside managed roots", "cache target");
	const outsideLogsTarget = join(root, "outside managed roots", "logs target");
	const outsideCacheSentinel = join(outsideCacheTarget, "outside-cache.keep");
	const outsideLogsSentinel = join(outsideLogsTarget, "outside-logs.keep");

	writeSentinel(dataSentinel, "application data\n");
	writeSentinel(selfExtractionSentinel, "self extraction state\n");
	writeSentinel(siblingDataSentinel, "sibling channel data\n");
	writeSentinel(siblingLogsSentinel, "sibling channel logs\n");
	writeSentinel(unrelatedDataSentinel, "unrelated application data\n");
	writeSentinel(unrelatedDocument, "unrelated user document\n");
	writeSentinel(outsideCacheSentinel, "outside cache target\n");
	writeSentinel(outsideLogsSentinel, "outside logs target\n");

	if (symlinkCacheIdentifier) {
		mkdirSync(caches, { recursive: true });
		// This is an intermediate component, not the final channel deletion
		// target. The manager must reject it before performing any cleanup.
		symlinkSync(outsideCacheTarget, cacheIdentifierRoot);
	}
	writeSentinel(siblingCacheSentinel, "sibling channel cache\n");
	writeSentinel(cacheSentinel, "application cache\n");
	writeSentinel(logsSentinel, "application logs\n");
	symlinkSync(outsideLogsTarget, join(logsRoot, "outside-target"));

	const installNonce = "0123456789abcdef0123456789abcdef";
	const recordedAppPathToken = appPathToken({
		app,
		channel,
		identifier,
		installNonce,
	});
	writeFileSync(
		manifest,
		`${JSON.stringify(
			{
				app_bundle_path: app,
				app_path_token: recordedAppPathToken,
				channel,
				data_path_versions: [1],
				identifier,
				install_nonce: installNonce,
				name,
				schema_version: 1,
				version,
			},
			null,
			2,
		)}\n`,
	);

	return {
		app,
		cacheIdentifierRoot,
		cacheRoot,
		cacheSentinel,
		dataRoot,
		dataSentinel,
		home,
		logsRoot,
		logsSentinel,
		manager,
		manifest,
		outsideCacheSentinel,
		outsideLogsSentinel,
		root,
		selfExtraction,
		selfExtractionSentinel,
		siblingCacheSentinel,
		siblingDataSentinel,
		siblingLogsSentinel,
		unrelatedDataSentinel,
		unrelatedDocument,
	};
};

// Exercise Launch Services with an actual Mach-O app. Record the bundle path
// atomically outside the installation so the signed payload remains untouched.
const probe = join(temporaryRoot, "launch-probe");
const buildLaunchProbe = () => {
	run("xcrun", ["clang", "-x", "objective-c", "-fobjc-arc", "-framework", "Foundation", "-o", probe, "-"], {
		input: `#import <Foundation/Foundation.h>
int main(void) {
	@autoreleasepool {
		NSString *app = NSBundle.mainBundle.bundlePath;
		NSString *root = app.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
		NSString *log = [root stringByAppendingPathComponent:@"launched bundle.txt"];
		return [app writeToFile:log atomically:YES encoding:NSUTF8StringEncoding error:nil] ? 0 : 1;
	}
}`,
	});
};

const createInitialInstallFixture = (extractor, zstd, { label = "initial self-extractor fixture", showProgress = true, launchable = true } = {}) => {
	const root = join(temporaryRoot, label);
	const home = join(root, "home directory with spaces");
	const applications = join(root, "Applications");
	const installedApp = join(applications, `${name}.app`);
	const outerMacos = join(installedApp, "Contents", "MacOS");
	const outerResources = join(installedApp, "Contents", "Resources");
	const installer = join(outerMacos, "installer");
	const outerMarker = join(outerResources, "outer-installer.keep");
	const archiveHash = "initial-install-fixture";
	const archive = join(outerResources, `${archiveHash}.tar.zst`);
	const tarPath = join(root, `${archiveHash}.tar`);
	const payloadRoot = join(root, "payload");
	const payloadApp = join(payloadRoot, `${name}.app`);
	const payloadResources = join(payloadApp, "Contents", "Resources");
	const payloadUninstaller = join(payloadResources, "uninstall");
	const installedMarker = join(payloadResources, "app.keep");
	const channelRoot = join(
		home,
		"Library",
		"Application Support",
		identifier,
		channel,
	);
	const manager = join(channelRoot, "uninstall");
	const manifest = join(channelRoot, ".electrobun-uninstall.json");
	const selfExtraction = join(channelRoot, "self-extraction");
	const openLog = join(root, "launched bundle.txt");

	mkdirSync(home, { recursive: true });
	mkdirSync(outerMacos, { recursive: true });
	mkdirSync(outerResources, { recursive: true });
	copyFileSync(extractor, installer);
	chmodSync(installer, 0o755);
	writeFileSync(outerMarker, "outer self-extractor\n");
	writeFileSync(
		join(outerResources, "metadata.json"),
		`${JSON.stringify({
			channel,
			hash: archiveHash,
			identifier,
			name,
			showProgress,
		})}\n`,
	);

	createAppBundle(payloadApp);
	const contents = join(payloadApp, "Contents");
	writeFileSync(join(contents, "Info.plist"), `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>launch-probe</string>
<key>CFBundleIdentifier</key><string>${identifier}</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSBackgroundOnly</key><true/>
</dict></plist>`);
	if (launchable) {
		mkdirSync(join(contents, "MacOS"));
		copyFileSync(probe, join(contents, "MacOS", "launch-probe"));
	}
	copyFileSync(extractor, payloadUninstaller);
	chmodSync(payloadUninstaller, 0o755);
	// Match Hutch's release archive path: extended metadata/AppleDouble files
	// are not application payloads and can otherwise precede the bundle root.
	run("tar", ["--no-xattrs", "-cf", tarPath, "-C", payloadRoot, `${name}.app`], {
		env: { ...process.env, COPYFILE_DISABLE: "1" },
	});
	run(zstd, ["-q", "-f", tarPath, "-o", archive]);

	return {
		archive,
		archiveHash,
		channelRoot,
		home,
		installedApp,
		installedMarker,
		installer,
		manager,
		manifest,
		openLog,
		outerMarker,
		root,
		selfExtraction,
		tarPath,
	};
};

const managerEnv = (fixture) => ({
	...process.env,
	HOME: fixture.home,
});

const assertUserStatePreserved = (fixture) => {
	for (const path of [
		fixture.dataSentinel,
		fixture.cacheSentinel,
		fixture.logsSentinel,
		fixture.siblingDataSentinel,
		fixture.siblingCacheSentinel,
		fixture.siblingLogsSentinel,
		fixture.unrelatedDataSentinel,
		fixture.unrelatedDocument,
		fixture.outsideCacheSentinel,
		fixture.outsideLogsSentinel,
	]) {
		assertExists(path);
	}
};

const assertUninstallDidNotStart = (fixture) => {
	for (const path of [
		fixture.app,
		fixture.manager,
		fixture.manifest,
		fixture.selfExtractionSentinel,
	]) {
		assertExists(path);
	}
	assertUserStatePreserved(fixture);
};

try {
	run(zig, ["build", "test"], { cwd: extractorRoot });
	run(zig, ["build"], { cwd: extractorRoot });
	const extractor = join(extractorRoot, "zig-out", "bin", "extractor");
	assertExists(extractor, "extractor build output is missing");
	const zstd = requireSystemZstd();

	// An expanded release has no extraction-created channel root. Its bundled
	// manager must establish records without modifying the already signed app.
	const expandedRoot = join(temporaryRoot, "expanded app fixture");
	const expandedHome = join(expandedRoot, "home");
	const expandedApp = join(expandedRoot, "Downloads", "Expanded App.app");
	const expandedChannel = join(expandedHome, "Library", "Application Support", identifier, channel);
	mkdirSync(expandedHome, { recursive: true });
	createAppBundle(expandedApp);
	const expandedResources = join(expandedApp, "Contents", "Resources");
	const expandedManager = join(expandedResources, "uninstall");
	copyFileSync(extractor, expandedManager);
	chmodSync(expandedManager, 0o555);
	const originalFiles = new Map(readdirSync(expandedResources).map((file) => [file, sha256File(join(expandedResources, file))]));
	for (const file of originalFiles.keys()) chmodSync(join(expandedResources, file), file === "uninstall" ? 0o555 : 0o444);
	for (const path of [expandedResources, dirname(expandedResources), expandedApp]) chmodSync(path, 0o555);
	assertNodeMissing(expandedChannel);
	run(expandedManager, ["--bootstrap-install", expandedChannel, "--quiet"], { env: { ...process.env, HOME: expandedHome } });
	const expandedManifestPath = join(expandedChannel, ".electrobun-uninstall.json");
	assert.equal(JSON.parse(readFileSync(expandedManifestPath, "utf8")).app_bundle_path, expandedApp);
	assert.equal(sha256File(join(expandedChannel, "uninstall")), sha256File(extractor));
	assert.deepEqual(readdirSync(expandedResources).sort(), [...originalFiles.keys()].sort());
	for (const [file, digest] of originalFiles) assert.equal(sha256File(join(expandedResources, file)), digest);
	assertNodeMissing(join(expandedChannel, "self-extraction"));
	const movedApp = join(expandedRoot, "Applications", "Expanded App.app");
	mkdirSync(dirname(movedApp), { recursive: true });
	// macOS requires write permission on a directory to rename it. The
	// read-only registration assertions above have already completed.
	chmodSync(expandedApp, 0o755);
	renameSync(expandedApp, movedApp);
	run(join(movedApp, "Contents", "Resources", "uninstall"), ["--bootstrap-install", expandedChannel, "--quiet"], { env: { ...process.env, HOME: expandedHome } });
	assert.equal(JSON.parse(readFileSync(expandedManifestPath, "utf8")).app_bundle_path, movedApp);
	const invalidExpandedRoot = join(expandedHome, "arbitrary-install-root");
	runExpectingFailure(join(movedApp, "Contents", "Resources", "uninstall"), ["--bootstrap-install", invalidExpandedRoot, "--quiet"], { env: { ...process.env, HOME: expandedHome } });
	assertNodeMissing(invalidExpandedRoot);
	// Restore fixture permissions for portable cleanup; registration above ran
	// while the app tree was not writable.
	for (const path of [movedApp, join(movedApp, "Contents"), join(movedApp, "Contents", "Resources")]) chmodSync(path, 0o755);

	buildLaunchProbe();
	const initialInstall = createInitialInstallFixture(extractor, zstd);
	const initialResult = run(initialInstall.installer, [], {
		cwd: initialInstall.root,
		env: {
			...process.env,
			ELECTROBUN_INSTALLER_UI_AUTOCLOSE: "1",
			HOME: initialInstall.home,
		},
	});
	assert.doesNotMatch(initialResult.stderr, /error\(SafeAllocator\): leaked/);
	waitForFile(initialInstall.openLog);
	assert.equal(readFileSync(initialInstall.openLog, "utf8"), initialInstall.installedApp);
	assertExists(initialInstall.installedApp);
	assertExists(initialInstall.installedMarker);
	assertNodeMissing(initialInstall.outerMarker);
	assertNodeMissing(initialInstall.archive);
	assertExists(initialInstall.manager);
	assert.equal(sha256File(initialInstall.manager), sha256File(extractor));
	const recipePath = join(
		initialInstall.selfExtraction,
		`${initialInstall.archiveHash}.recipe.json`,
	);
	assertExists(recipePath);
	assertRecipeMatchesInstalled(recipePath, initialInstall.installedApp, {
		sha256: sha256File(initialInstall.tarPath),
		size: statSync(initialInstall.tarPath).size,
	});
	assert.equal(
		readdirSync(initialInstall.selfExtraction).some((entry) => entry.endsWith(".tar")),
		false,
		"completed install retained a full updater tar",
	);
	assert.equal(
		readdirSync(initialInstall.selfExtraction).some((entry) =>
			entry.endsWith(".partial"),
		),
		false,
		"completed install retained partial updater state",
	);
	for (const staleTransactionPath of [
		`${initialInstall.selfExtraction}.partial`,
		`${initialInstall.selfExtraction}.previous`,
		`${initialInstall.installedApp}.previous`,
	]) {
		assertNodeMissing(
			staleTransactionPath,
			`completed install retained transaction state at ${staleTransactionPath}`,
		);
	}
	const installedManifest = JSON.parse(
		readFileSync(initialInstall.manifest, "utf8"),
	);
	assert.equal(installedManifest.schema_version, 1);
	assert.equal(installedManifest.identifier, identifier);
	assert.equal(installedManifest.name, name);
	assert.equal(installedManifest.channel, channel);
	assert.equal(installedManifest.version, version);
	assert.equal(installedManifest.app_bundle_path, initialInstall.installedApp);
	assert.match(installedManifest.install_nonce, /^[0-9a-f]{32}$/);
	assert.deepEqual(installedManifest.data_path_versions, [1]);
	assert.equal(
		installedManifest.app_path_token,
		appPathToken({
			app: initialInstall.installedApp,
			channel,
			identifier,
			installNonce: installedManifest.install_nonce,
		}),
	);
	const initialInstallUserData = join(
		initialInstall.channelRoot,
		"user-data.keep",
	);
	writeFileSync(initialInstallUserData, "preserve after initial install\n");
	run(initialInstall.manager, ["--uninstall", "--quiet"], {
		cwd: initialInstall.root,
		env: managerEnv(initialInstall),
		timeout: 30_000,
	});
	assertNodeMissing(initialInstall.installedApp);
	assertNodeMissing(initialInstall.selfExtraction);
	assertNodeMissing(initialInstall.manager);
	assertNodeMissing(initialInstall.manifest);
	assertExists(initialInstallUserData);

	const hiddenInstall = createInitialInstallFixture(extractor, zstd, { label: "hidden progress fixture", showProgress: false });
	const hiddenResult = run(hiddenInstall.installer, [], {
		cwd: hiddenInstall.root,
		env: {
			...process.env,
			ELECTROBUN_INSTALLER_UI_AUTOCLOSE: "1",
			HOME: hiddenInstall.home,
		},
	});
	assert.doesNotMatch(hiddenResult.stderr, /error\(SafeAllocator\): leaked/);
	waitForFile(hiddenInstall.openLog);
	assertExists(hiddenInstall.installedMarker);
	assertExists(hiddenInstall.manager);
	assertExists(hiddenInstall.manifest);
	assert.equal(readFileSync(hiddenInstall.openLog, "utf8"), hiddenInstall.installedApp);

	// Preserve coverage of the former fixture's missing executable. A successful
	// spawn of open must not be mistaken for a successful application launch.
	const broken = createInitialInstallFixture(extractor, zstd, { label: "missing executable", launchable: false });
	const rejected = runExpectingFailure(broken.installer, [], {
		cwd: broken.root,
		env: { ...managerEnv(broken), ELECTROBUN_INSTALLER_UI_AUTOCLOSE: "1" },
	});
	assert.match(rejected.stderr, /installed, but it could not be launched/);
	assert.doesNotMatch(rejected.stderr, /error\(SafeAllocator\): leaked/);
	assertExists(broken.installedMarker);
	assertNodeMissing(broken.openLog);

	const hiddenFailure = createInitialInstallFixture(extractor, zstd, { label: "hidden progress failure", showProgress: false });
	writeFileSync(hiddenFailure.archive, "corrupt compressed archive");
	const failedInstall = runExpectingFailure(hiddenFailure.installer, [], {
		cwd: hiddenFailure.root,
		env: { ...process.env, ELECTROBUN_INSTALLER_UI_AUTOCLOSE: "1", HOME: hiddenFailure.home },
	});
	assert.match(failedInstall.stderr, /Installation failed:/);
	assertNodeMissing(hiddenFailure.manager);
	assertNodeMissing(hiddenFailure.openLog);

	const appOnly = createFixture(extractor, "app only");
	run(appOnly.manager, ["--uninstall", "--quiet"], {
		cwd: appOnly.root,
		env: managerEnv(appOnly),
		timeout: 30_000,
	});
	assertNodeMissing(appOnly.app);
	assertNodeMissing(appOnly.selfExtraction);
	assertNodeMissing(appOnly.manager);
	assertNodeMissing(appOnly.manifest);
	assertExists(appOnly.dataRoot);
	assertUserStatePreserved(appOnly);

	const appAndData = createFixture(extractor, "app and data");
	run(appAndData.manager, ["--quiet", "--delete-data"], {
		cwd: appAndData.root,
		env: managerEnv(appAndData),
		timeout: 30_000,
	});
	assertNodeMissing(appAndData.app);
	assertNodeMissing(appAndData.dataRoot);
	assertNodeMissing(appAndData.cacheRoot);
	assertNodeMissing(appAndData.logsRoot);
	for (const path of [
		appAndData.siblingDataSentinel,
		appAndData.siblingCacheSentinel,
		appAndData.siblingLogsSentinel,
		appAndData.unrelatedDataSentinel,
		appAndData.unrelatedDocument,
		appAndData.outsideCacheSentinel,
		appAndData.outsideLogsSentinel,
	]) {
		assertExists(path);
	}

	const symlinkedCache = createFixture(extractor, "intermediate symlink", {
		symlinkCacheIdentifier: true,
	});
	runExpectingFailure(
		symlinkedCache.manager,
		["--quiet", "--delete-data"],
		{
			cwd: symlinkedCache.root,
			env: managerEnv(symlinkedCache),
		},
	);
	assert.equal(lstatSync(symlinkedCache.cacheIdentifierRoot).isSymbolicLink(), true);
	assertUninstallDidNotStart(symlinkedCache);
	assertExists(symlinkedCache.siblingLogsSentinel);

	const tampered = createFixture(extractor, "tampered manifest");
	const protectedApp = join(
		tampered.root,
		"Applications",
		"Unrelated Protected App.app",
	);
	createAppBundle(protectedApp, unrelatedIdentifier);
	const tamperedManifest = JSON.parse(readFileSync(tampered.manifest, "utf8"));
	tamperedManifest.app_bundle_path = protectedApp;
	writeFileSync(
		tampered.manifest,
		`${JSON.stringify(tamperedManifest, null, 2)}\n`,
	);
	runExpectingFailure(tampered.manager, ["--uninstall", "--quiet"], {
		cwd: tampered.root,
		env: managerEnv(tampered),
	});
	assertExists(protectedApp);
	assertUninstallDidNotStart(tampered);

	console.log(
		"macOS uninstaller integration passed (expanded/read-only bootstrap and relocation, progress opt-out success/failure, Launch Services handoff and rejection, initial install, app-only, app-and-data, preservation, symlink safety, stale-manifest rejection)",
	);
} finally {
	makeFixtureDirectoriesWritable(temporaryRoot);
	rmSync(temporaryRoot, { force: true, recursive: true, maxRetries: 3 });
}
