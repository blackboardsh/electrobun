import {
	appendFileSync,
	existsSync,
	mkdirSync,
	readFileSync,
	realpathSync,
	renameSync,
	writeFileSync,
} from "node:fs";
import { basename, dirname, join, resolve } from "node:path";
import Electrobun, { app, Insights, Updater, Utils, type UpdateStatusEntry } from "electrobun/bun";
import { control } from "../control";
import { assertLifecycleRuntime } from "../runtime";
import { holdRequestedInstance } from "../held-instance";
import { checkLiveHelper } from "../live-helper";

type FixtureEvent = {
	time: string;
	pid: number;
	event: string;
	version?: string;
	details?: unknown;
};

type BlockedRecovery = { transactionId: string; sourceHash: string; targetHash: string; phase?: "swapping" | "integrating" };
let expectedBlockedRecovery: BlockedRecovery | undefined;
let expectedPreviousFailure: BlockedRecovery | undefined;

const expectedBlockerError = (expected: BlockedRecovery, message: string) =>
	expected.phase === "integrating" ? message === "WindowsManagerCopyFailed" : /\bAccessDenied\b/.test(message);

const normalizePath = (path: string) => {
	const normalized = (process.platform === "win32" ? realpathSync.native(path) : resolve(path)).replaceAll("\\", "/");
	return process.platform === "win32" ? normalized.toLowerCase() : normalized;
};

const appendEvent = (event: string, version?: string, details?: unknown) => {
	mkdirSync(control.signalDirectory, { recursive: true });
	const entry: FixtureEvent = {
		time: new Date().toISOString(),
		pid: process.pid,
		event,
		version,
		details,
	};
	appendFileSync(control.eventLogPath, `${JSON.stringify(entry)}\n`, "utf8");
};

const writeJsonAtomically = (path: string, value: unknown) => {
	mkdirSync(dirname(path), { recursive: true });
	const partial = `${path}.${process.pid}.partial`;
	writeFileSync(partial, `${JSON.stringify(value)}\n`, "utf8");
	renameSync(partial, path);
};

const fail = (error: unknown, version?: string) => {
	const message = error instanceof Error ? error.stack || error.message : String(error);
	appendEvent("failed", version, { message });
	writeJsonAtomically(control.failurePath, {
		runToken: control.runToken,
		version,
		message,
	});
	Utils.quit(1);
};

let resolveReconciledResult: ((entry: UpdateStatusEntry) => void) | undefined;
let runningVersion = control.builtVersion;
const reconciledResult = new Promise<UpdateStatusEntry>((resolvePromise) => {
	resolveReconciledResult = resolvePromise;
});

const recordStatus = (entry: UpdateStatusEntry) => {
	appendEvent("updater-status", runningVersion, entry);
	if (entry.status === "error") {
		const expected = expectedBlockedRecovery || expectedPreviousFailure;
		if (expected && runningVersion === control.patchTargetVersion &&
			entry.details?.currentHash === expected.sourceHash &&
			entry.details?.latestHash === expected.targetHash &&
			entry.message.startsWith(`Update to ${control.fallbackTargetVersion} failed during ${expected.phase ?? "swapping"}: `) &&
			expectedBlockerError(expected, entry.details?.errorMessage || "")) {
			appendEvent("expected-update-failure", runningVersion, { transactionId: expected.transactionId, status: entry });
			resolveReconciledResult?.(entry);
			return;
		}
		fail(new Error(`Updater reported failure: ${entry.message}`), runningVersion);
		return;
	}
	if (entry.status === "complete") resolveReconciledResult?.(entry);
};

const waitForReconciledResult = async (status: "complete" | "error"): Promise<UpdateStatusEntry> => {
	let timeout: ReturnType<typeof setTimeout> | undefined;
	try {
		const result = await Promise.race([
			reconciledResult,
			new Promise<never>((_resolve, reject) => {
				timeout = setTimeout(
					() => reject(new Error("timed out waiting for reconciled update result")),
					15_000,
				);
			}),
		]);
		if (result.status !== status) throw new Error(`Expected ${status} result, got ${JSON.stringify(result)}`);
		return result;
	} finally {
		if (timeout) clearTimeout(timeout);
	}
};

const run = async () => {
	const runtime = assertLifecycleRuntime(control.mainProcess, control.runtimeVersion);
	if (await holdRequestedInstance({ appendEvent, writeJsonAtomically })) return;
	if (process.platform === "win32" && existsSync(control.updateActivationPath)) {
		const activation = JSON.parse(readFileSync(control.updateActivationPath, "utf8"));
		if (activation.blockedRecovery || activation.expectedPreviousFailure) {
			const recovery = (activation.blockedRecovery || activation.expectedPreviousFailure) as BlockedRecovery;
			if (activation.runToken !== control.runToken || activation.targetVersion !== control.fallbackTargetVersion ||
				(recovery.phase !== undefined && recovery.phase !== "swapping" && recovery.phase !== "integrating") ||
				!/^\w+$/.test(recovery.sourceHash) || !/^\w+$/.test(recovery.targetHash) || !/^[0-9a-f]{32}$/.test(recovery.transactionId)) {
				throw new Error("Invalid blocked-update recovery activation");
			}
			if (activation.blockedRecovery) expectedBlockedRecovery = recovery;
			else expectedPreviousFailure = recovery;
		}
	}
	Updater.onStatusChange(recordStatus);
	const localInfo = await Updater.getLocalInfo();
	if (localInfo.version !== control.builtVersion) {
		throw new Error(
			`packaged fixture version mismatch: ${JSON.stringify({ local: localInfo.version, built: control.builtVersion })}`,
		);
	}
	runningVersion = localInfo.version;
	appendEvent("launched", localInfo.version, {
		...runtime,
		hash: localInfo.hash,
		channel: localInfo.channel,
		identifier: localInfo.identifier,
		baseUrl: localInfo.baseUrl,
	});

	if (
		localInfo.identifier !== control.identifier ||
		localInfo.channel !== control.channel
	) {
		throw new Error(
			`unexpected installed identity ${localInfo.identifier}/${localInfo.channel}`,
		);
	}
	const releaseSequence = [
		control.initialVersion,
		control.intermediateVersion,
		control.patchTargetVersion,
		control.fallbackTargetVersion,
	];
	if (!releaseSequence.includes(localInfo.version)) {
		throw new Error(
			`packaged version ${localInfo.version} is outside the fixture lifecycle`,
		);
	}

	const appDataFolder = await Updater.appDataFolder();
	const runningAppBundlePath =
		process.platform === "darwin"
			? resolve(dirname(process.execPath), "..", "..")
			: resolve(dirname(process.execPath), "..");
	const scopedLaunch =
		normalizePath(appDataFolder) === normalizePath(control.channelRoot) &&
		normalizePath(runningAppBundlePath) ===
			normalizePath(control.appBundlePath);
	if (control.managedServices && scopedLaunch) {
		const installationId = app.getInstallationId();
		const insightsId = Insights.getInstallationId();
		if (!installationId || installationId !== insightsId) {
			throw new Error("Managed updates and Insights did not resolve the same installation ID");
		}
		appendEvent("installation-identity", localInfo.version, { installationId, insightsId });
		if (!Insights.track("lifecycle.launched", { runToken: control.runToken, version: localInfo.version, hash: localInfo.hash })) {
			throw new Error("The explicitly opted-in lifecycle custom event was rejected");
		}
		Insights.flush();
		// Keep this short-lived fixture alive through the reporter's first wake.
		// Final close events remain durable and are verified on the next launch.
		await new Promise(resolve => setTimeout(resolve, 1500));
	}
	if (control.managedServices && existsSync(control.identityProbePath)) {
		const probe = JSON.parse(readFileSync(control.identityProbePath, "utf8")) as { runToken?: string; probeToken?: string };
		if (!scopedLaunch || probe.runToken !== control.runToken || typeof probe.probeToken !== "string") {
			throw new Error("Installation identity probe did not use the isolated app profile");
		}
		appendEvent("installation-probed", localInfo.version, { probeToken: probe.probeToken });
		Utils.quit(0);
		return;
	}
	// Setup may relaunch v1 as part of installation. The harness activates the
	// updater only after it has prepared the v1-compatible stable scope.
	if (!existsSync(control.updateActivationPath)) {
		appendEvent("ignored-installer-relaunch", localInfo.version, {
			appDataFolder,
			runningAppBundlePath,
			expectedChannelRoot: control.channelRoot,
			expectedAppBundlePath: control.appBundlePath,
		});
		Utils.quit(0);
		return;
	}
	const activation = JSON.parse(
		readFileSync(control.updateActivationPath, "utf8"),
	) as { runToken?: unknown; targetVersion?: unknown };
	if (
		activation.runToken !== control.runToken ||
		typeof activation.targetVersion !== "string" ||
		!releaseSequence.includes(activation.targetVersion)
	) {
		throw new Error(`invalid update activation: ${JSON.stringify(activation)}`);
	}
	if (!scopedLaunch) {
		throw new Error(
			`running install scope did not resolve to the migrated physical root: ${JSON.stringify({ appDataFolder, runningAppBundlePath, expectedChannelRoot: control.channelRoot, expectedAppBundlePath: control.appBundlePath })}`,
		);
	}
	const standaloneManagerPath = join(
		control.channelRoot,
		process.platform === "win32" ? "uninstall.exe" : "uninstall",
	);
	const uninstallManifestPath = join(
		control.channelRoot,
		".electrobun-uninstall.json",
	);
	if (
		!existsSync(standaloneManagerPath) ||
		!existsSync(uninstallManifestPath)
	) {
		throw new Error(
			`launcher did not bootstrap v2 install integration: ${JSON.stringify({ standaloneManagerPath, uninstallManifestPath })}`,
		);
	}

	const installedRootName = basename(control.channelRoot);
	if (process.env["ELECTROBUN_INSTALL_ROOT_NAME"] !== installedRootName) {
		throw new Error(
			`launcher did not publish the physical install root: ${JSON.stringify({ actual: process.env["ELECTROBUN_INSTALL_ROOT_NAME"], expected: installedRootName })}`,
		);
	}
	const userDataSentinelPath = join(
		Utils.paths.userData,
		"updater-lifecycle-user-data.json",
	);
	const browserProfileSentinelPath = join(
		control.browserProfileRoot,
		"updater-lifecycle-profile.json",
	);
	if (
		normalizePath(Utils.paths.userData) !== normalizePath(control.channelRoot) ||
		basename(Utils.paths.userCache) !== installedRootName ||
		basename(Utils.paths.userLogs) !== installedRootName
	) {
		throw new Error(
			`app-scoped paths did not preserve the physical install root: ${JSON.stringify({ userData: Utils.paths.userData, userCache: Utils.paths.userCache, userLogs: Utils.paths.userLogs, expectedUserData: control.channelRoot, expectedRootName: installedRootName })}`,
		);
	}

	if (existsSync(control.bootstrapVerificationPath)) {
		if (localInfo.version !== control.patchTargetVersion) {
			throw new Error(
				`bootstrap repair must run on ${control.patchTargetVersion}, not ${localInfo.version}`,
			);
		}
		appendEvent("target-bootstrap-repaired", localInfo.version, {
			standaloneManagerPath,
			uninstallManifestPath,
		});
		Utils.quit(0);
		return;
	}

	const currentIndex = releaseSequence.indexOf(localInfo.version);
	const targetIndex = releaseSequence.indexOf(activation.targetVersion);
	if (localInfo.version === activation.targetVersion) {
		const preservedUserData = JSON.parse(
			readFileSync(userDataSentinelPath, "utf8"),
		);
		const preservedBrowserProfile = JSON.parse(
			readFileSync(browserProfileSentinelPath, "utf8"),
		);
		const expectedVisits =
			localInfo.version === control.patchTargetVersion
				? []
				: [control.patchTargetVersion];
		if (
			preservedUserData.runToken !== control.runToken ||
			preservedUserData.value !== "preserved-across-update" ||
			JSON.stringify(preservedUserData.visitedVersions) !==
				JSON.stringify(expectedVisits)
		) {
			throw new Error(
				`user data did not preserve the expected update chain: ${JSON.stringify({ preservedUserData, expectedVisits })}`,
			);
		}
		if (
			preservedBrowserProfile.runToken !== control.runToken ||
			preservedBrowserProfile.value !== "profile-preserved-across-update"
		) {
			throw new Error(
				`v1 browser profile was not preserved: ${JSON.stringify(preservedBrowserProfile)}`,
			);
		}
		appendEvent("user-data-preserved", localInfo.version, {
			userData: Utils.paths.userData,
			userCache: Utils.paths.userCache,
			userLogs: Utils.paths.userLogs,
			browserProfileRoot: control.browserProfileRoot,
		});
		writeJsonAtomically(userDataSentinelPath, {
			...preservedUserData,
			visitedVersions: [...expectedVisits, localInfo.version],
		});
		const reconciledStatus = await waitForReconciledResult("complete");
		appendEvent("update-result-reconciled", localInfo.version, reconciledStatus);
		if (control.liveHelper) {
			appendEvent("target-helper-ready", localInfo.version, await checkLiveHelper(Electrobun, localInfo.version));
		}
		const relaunchSentinelPath =
			localInfo.version === control.patchTargetVersion
				? control.patchRelaunchSentinelPath
				: control.fallbackRelaunchSentinelPath;
		writeJsonAtomically(relaunchSentinelPath, {
			runToken: control.runToken,
			pid: process.pid,
			version: localInfo.version,
			hash: localInfo.hash,
			identifier: localInfo.identifier,
			channel: localInfo.channel,
		});
		appendEvent("target-relaunched", localInfo.version, {
			hash: localInfo.hash,
		});
		if (control.managedServices) {
			// The Cloud adapter verifies delivery while this real app is alive.
			// Once acknowledged by the harness, use the ordinary quit path so
			// the native core persists its final close/duration for the next open.
			const deadline = Date.now() + 120_000;
			for (;;) {
				if (existsSync(control.managedExitPath)) {
					const request = JSON.parse(readFileSync(control.managedExitPath, "utf8")) as { runToken?: string; pid?: number };
					if (request.runToken === control.runToken && request.pid === process.pid) break;
				}
				if (Date.now() >= deadline) throw new Error("Managed lifecycle did not finish its app checks");
				await new Promise(resolve => setTimeout(resolve, 100));
			}
		}
		Utils.quit(0);
		return;
	}

	const supportedTransition =
		(localInfo.version === control.initialVersion &&
			activation.targetVersion === control.patchTargetVersion &&
			targetIndex === currentIndex + 2) ||
		(localInfo.version === control.patchTargetVersion &&
			activation.targetVersion === control.fallbackTargetVersion &&
			targetIndex === currentIndex + 1);
	if (!supportedTransition) {
		throw new Error(
			`unsupported fixture update transition ${localInfo.version} -> ${activation.targetVersion}`,
		);
	}
	if (localInfo.version === control.initialVersion) {
		appendEvent("integration-bootstrapped", localInfo.version, {
			standaloneManagerPath,
			uninstallManifestPath,
		});
		mkdirSync(Utils.paths.userData, { recursive: true });
		mkdirSync(control.browserProfileRoot, { recursive: true });
		writeJsonAtomically(userDataSentinelPath, {
			runToken: control.runToken,
			value: "preserved-across-update",
			visitedVersions: [],
		});
		writeJsonAtomically(browserProfileSentinelPath, {
			runToken: control.runToken,
			value: "profile-preserved-across-update",
		});
		appendEvent("user-data-seeded", localInfo.version, {
			userData: Utils.paths.userData,
			userCache: Utils.paths.userCache,
			userLogs: Utils.paths.userLogs,
			browserProfileRoot: control.browserProfileRoot,
		});
	} else {
		const preservedUserData = JSON.parse(
			readFileSync(userDataSentinelPath, "utf8"),
		);
		const preservedBrowserProfile = JSON.parse(
			readFileSync(browserProfileSentinelPath, "utf8"),
		);
		if (
			preservedUserData.runToken !== control.runToken ||
			JSON.stringify(preservedUserData.visitedVersions) !==
				JSON.stringify([control.patchTargetVersion]) ||
			preservedBrowserProfile.runToken !== control.runToken
		) {
			throw new Error(
				`intermediate release state was not preserved: ${JSON.stringify({ preservedUserData, preservedBrowserProfile })}`,
			);
		}
		appendEvent("source-data-preserved", localInfo.version, {
			userData: Utils.paths.userData,
			browserProfileRoot: control.browserProfileRoot,
		});
	}

	if (expectedBlockedRecovery) {
		const { transactionId, sourceHash, targetHash } = expectedBlockedRecovery;
		const result = JSON.parse(readFileSync(join(control.channelRoot, `.electrobun-update-${transactionId}.result.json`), "utf8"));
		if (localInfo.hash !== sourceHash || result.transaction_id !== transactionId || result.success !== false ||
			result.phase !== (expectedBlockedRecovery.phase ?? "swapping") ||
			!expectedBlockerError(expectedBlockedRecovery, result.message) || result.hash !== targetHash ||
			result.identifier !== control.identifier || result.channel !== control.channel) {
			throw new Error(`The blocked apply did not recover its original application: ${JSON.stringify(result)}`);
		}
		if (existsSync(join(control.channelRoot, "self-extraction", ".electrobun-prepared-update.json")) ||
			existsSync(`${control.appBundlePath}.prepared-${targetHash}`)) {
			throw new Error("Failed apply left a prepared pointer or stage before recovery");
		}
		appendEvent("failed-update-recovery-started", localInfo.version, expectedBlockedRecovery);
		if (expectedBlockedRecovery.phase === "integrating") {
			// Prove that the automatically restored app can start its old binary
			// before the next, independent blocked-directory/retry scenario.
			await waitForReconciledResult("error");
			const restored = await checkLiveHelper(Electrobun, localInfo.version);
			appendEvent("rollback-helper-ready", localInfo.version, {
				...restored, transactionId, launcherPid: Number(process.env.ELECTROBUN_LAUNCHER_PID),
			});
			Utils.quit(0);
			return;
		}
	}
	// Recovery deliberately starts preparation immediately. Waiting for the
	// harness first would conceal a helper that relaunched us while still locked.
	const available = await Updater.checkForUpdate();
	if (available.error) throw new Error(available.error);
	if (
		!available.updateAvailable ||
		available.version !== activation.targetVersion
	) {
		throw new Error(
			`expected ${activation.targetVersion} update, received ${JSON.stringify(available)}`,
		);
	}

	appendEvent("download-started", localInfo.version, {
		targetHash: available.hash,
	});
	await Updater.downloadUpdate();
	const prepared = Updater.updateInfo();
	if (!prepared?.updateReady || prepared.error) {
		throw new Error(`update was not prepared: ${JSON.stringify(prepared)}`);
	}
	appendEvent("download-completed", localInfo.version, prepared);
	if (expectedBlockedRecovery) {
		appendEvent("failed-update-reprepared", localInfo.version, expectedBlockedRecovery);
		const deadline = Date.now() + 60_000;
		for (;;) {
			if (existsSync(control.windowsRetryPath)) {
				const retry = JSON.parse(readFileSync(control.windowsRetryPath, "utf8"));
				if (retry.runToken === control.runToken && retry.transactionId === expectedBlockedRecovery.transactionId) break;
				throw new Error("Mismatched blocked-update retry acknowledgment");
			}
			if (Date.now() >= deadline) throw new Error("The harness did not release the Windows update blocker");
			await new Promise(resolve => setTimeout(resolve, 100));
		}
	}

	if (control.liveHelper) {
		const witness = await checkLiveHelper(Electrobun, localInfo.version, prepared.hash);
		appendEvent("source-helper-survived-veto", localInfo.version, witness);
	}
	await Updater.applyUpdate();
	appendEvent("apply-returned", localInfo.version);
};

run().catch((error) => fail(error));
