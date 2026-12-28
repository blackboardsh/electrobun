import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { EventEmitter } from "node:events";
import { chmodSync, cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, symlinkSync, unlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join, relative } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { runInNewContext } from "node:vm";
import test from "node:test";
import { windowsSigningTargets } from "./windows-signing-test.mjs";
import { assertLifecycleInstallation, assertLifecycleProfile } from "./updater-lifecycle-host.mjs";
import {
	parseUpdaterLifecycleBackend,
	parseWindowsLifecycleMode,
	updaterLifecycleFixturePath,
	writeUpdaterLifecycleControl,
	updaterLifecycleRuntimeControl,
	updaterLifecycleLaunchEnvironment,
} from "./updater-lifecycle-fixture.mjs";
import { parseMacosExpandedMode, snapshotMacosBundle, expandedLifecycleUpdatePlan, writeExpandedPostWrapHook } from "./updater-lifecycle-macos.mjs";
import { runLifecycleCommand, snapshotLifecycleTree } from "./updater-lifecycle-diagnostics.mjs";
import { checkLiveHelper } from "../test-apps/updater-lifecycle/src/live-helper.ts";

// Exercise the real runner's orchestration with fake expensive build/desktop
// operations. Importing the executable directly would start a native lifecycle.
const lifecycleSource = readFileSync(new URL("./test-updater-lifecycle.mjs", import.meta.url), "utf8");
function lifecycleFunction(start, end) {
	const from = lifecycleSource.indexOf(start);
	const to = lifecycleSource.indexOf(end, from);
	assert.ok(from >= 0 && to > from, `missing lifecycle function boundary: ${start}`);
	return lifecycleSource.slice(from, to);
}

test("live updater helper checks the same handle before and after veto and remains owned until quit", async () => {
	for (const fault of [null, "old release", "missing veto", "lost stage", "replacement", "stale reply", "exited"]) {
		const events = new EventEmitter();
		const actions = [];
		let reply;
		const child = {
			write([tag]) {
				actions.push(tag);
				reply = Buffer.alloc(10);
				reply.write(fault === "old release" ? "1.0.0" : "3.0.0");
				reply[5] = fault === "stale reply" ? 1 : tag;
				reply.writeUInt32LE(fault === "replacement" && tag === 2 ? 82 : 81, 6);
				return 1;
			},
			read(stream, dest) {
				assert.equal(stream, "stdout");
				const count = reply.copy(dest, 0, 0, 3);
				reply = reply.subarray(count);
				return count;
			},
			wait: () => fault === "exited" ? { kind: "exited", code: 1 } : null,
			release: () => actions.push("release"),
		};
		const sdk = {
			events,
			Sidecar: { start(name) { actions.push(name); return child; } },
			Updater: {
				async applyUpdate() {
					actions.push("apply");
					if (fault === "missing veto") return;
					const event = {};
					events.emit("before-quit", event);
					assert.deepEqual(event.response, { allow: false });
				},
				updateInfo: () => ({ updateReady: fault !== "lost stage", hash: "next" }),
			},
		};
		const probe = checkLiveHelper(sdk, "3.0.0", "next");
		if (!fault) {
			assert.deepEqual(await probe, { version: "3.0.0", pid: 81, vetoedHash: "next" });
			assert.deepEqual(actions, ["witness", 1, "apply", 2]);
			actions.length = 0;
			assert.deepEqual(await checkLiveHelper(sdk, "3.0.0"), { version: "3.0.0", pid: 81 });
			assert.deepEqual(actions, ["witness", 1], "target must not start another update");
		} else {
			await assert.rejects(probe, /Unexpected installed helper|Veto did not retain|replaced the running helper/, fault);
			assert.equal(actions.at(-1), "release");
		}
		assert.equal(events.listenerCount("before-quit"), 0, "real retry must be free to exit");
	}
});

test("live updater helper cleanup checks the current process and child independently", async () => {
	const probes = [];
	const alive = new Set([83]);
	const verify = runInNewContext(`${lifecycleFunction("async function verifyHelperShutdown(", "\nfunction createFixtureProject(")}\nverifyHelperShutdown`, {
		assert, relaunchTimeoutMs: 100,
		recordedEvents: () => [81, 83].map(pid => ({
			event: "source-helper-survived-veto", version: "3.0.0", pid: pid - 1,
			details: { version: "3.0.0", pid, vetoedHash: "next" },
		})),
		waitFor(label, check) { const result = check(); if (!result) throw new Error(label); return result; },
		process: { kill(pid, signal) {
			assert.equal(signal, 0);
			probes.push(pid);
			if (!alive.has(pid)) throw Object.assign(new Error(), { code: "ESRCH" });
		} },
	});
	await assert.rejects(verify(1, "3.0.0", "next"), /sidecar 83 cleanup/);
	alive.clear();
	await verify(1, "3.0.0", "next");
	assert.deepEqual(probes, [82, 83, 82, 83]);
});

test("Windows rollback requires a post-swap failure and the original helper from the restored launch", async () => {
	const runner = [
		lifecycleFunction("function exactlyOne(", "\nfunction commandText("),
		lifecycleFunction("async function verifyHelperShutdown(", "\nfunction createFixtureProject("),
		lifecycleFunction("async function verifyWindowsIntegrationRollback(", "\nasync function verifyWindowsExtraInstance("),
		"verifyWindowsIntegrationRollback",
	].join("\n");
	for (const fault of [null, "before swap", "wrong helper", "old transaction", "leaked process"]) {
		const transactionId = "1".repeat(32);
		const windowsBlockers = new Set();
		const events = [];
		let activation;
		let result;
		const verify = runInNewContext(runner, {
			assert, join, windowsBlockers, completedUpdateResults: [], relaunchTimeoutMs: 500,
			appBundlePath: "app", signalDirectory: "signals", channelRoot: "channel", token: "run",
			updateActivationPath: "activate", recordedEvents: () => events,
			platform: { uninstallerPath: () => "uninstall.exe", versionPath: () => "version.json" },
			pathExists: path => path.endsWith(".result.json") && Boolean(result),
			readJson: path => path === "version.json" ? { hash: "old" } : result,
			waitFor(label, check) { const value = check(); if (!value) throw new Error(label); return value; },
			process: { kill(pid) {
				if (fault === "leaked process" && pid === 14) return true;
				throw Object.assign(new Error(), { code: "ESRCH" });
			} },
			createWindowsBlocker(label, path) {
				const blocker = { label, path };
				windowsBlockers.add(blocker);
				return blocker;
			},
			launchInstalledApp() {
				events.push({ event: "source-helper-survived-veto", version: "3.0.0", pid: 10,
					details: { version: "3.0.0", pid: 11, vetoedHash: "next" } });
				return { exitCode: 0 };
			},
			waitForWindowsApplyPlan: () => ({ transaction_id: transactionId }),
			writeSignalJson(path, value) { if (path === "activate") activation = value.blockedRecovery; },
			releaseWindowsBlocker(blocker) {
				windowsBlockers.delete(blocker);
				if (blocker.label !== "rollback-directory") return;
				assert.equal([...windowsBlockers][0].path, "uninstall.exe", "keep the manager locked through the swap");
				assert.equal(activation.phase, "integrating");
				result = { transaction_id: activation.transactionId, success: false, hash: "next",
					phase: fault === "before swap" ? "swapping" : "integrating", message: "WindowsManagerCopyFailed" };
				events.push({ event: "launched", pid: 13, details: { hash: "old" } },
					{ event: "expected-update-failure", pid: 13, details: { transactionId } },
					{ event: "rollback-helper-ready", pid: 13, version: "3.0.0", details: {
						transactionId: fault === "old transaction" ? "stale" : transactionId, launcherPid: 12,
						version: fault === "wrong helper" ? "4.0.0" : "3.0.0", pid: 14,
					} });
			},
		});
		const checked = verify({ metadata: { version: "3.0.0", hash: "old" } }, { metadata: { version: "4.0.0", hash: "next" } });
		if (fault) await assert.rejects(checked, /swapping|own release|stale|sidecar 14 cleanup/, fault);
		else await checked;
		assert.equal(windowsBlockers.size, 0, "both fixture handles must close on failure too");
	}
});

test("install-uninstall focus rejects JavaScript fixtures without a direct-host probe", () => {
	for (const backend of ["bun", "cottontail", "zig"]) {
		for (const fromEnvironment of [false, true]) {
			const parse = runInNewContext(`${lifecycleFunction("function parseFocus(args)", "\nfunction pathExists")}\nparseFocus`, {
				assert, backend, process: { env: fromEnvironment ? { ELECTROBUN_UPDATER_E2E_FOCUS: "install-uninstall" } : {} },
			});
			const args = fromEnvironment ? [] : ["--focus=install-uninstall"];
			if (backend === "zig") assert.equal(parse(args), "install-uninstall");
			else assert.throws(() => parse(args), /requires --backend=zig/);
			assert.equal(parse(["--focus=full"]), "full", "existing full lifecycle must retain every backend");
		}
	}
});

test("install-uninstall focus builds only v1 and requires launch before cleanup", async () => {
	for (const windowsHeadless of [false, true]) {
		for (const failedOperation of [undefined, "probe", "uninstall"]) {
			const calls = [];
			const record = name => async () => {
				calls.push(name);
				if (failedOperation === name) throw new Error(`${name} failed`);
			};
			const environment = {
				console: { log() {} }, process: { arch: "arm64", env: {} }, assert,
				platform: { name: "Windows", updatePlatform: "win", updateArch: "arm64" },
				fixtureTarget: { os: "windows", arch: "arm64" }, backend: "zig",
				focus: "install-uninstall", windowsHeadless, windowsSigning: true, macosExpanded: false,
				runtimeControl: {}, temporaryRoot: "/fixture", identifier: "dev.fixture", appName: "Fixture",
				CHANNEL: "stable", INITIAL_VERSION: "1.0.0", requests: [],
				prepareHutch: record("prepare"), windowsTestSigner: undefined,
				createWindowsTestSigner() { calls.push("signer"); return { thumbprint: "fixture" }; },
				lifecycleHost: undefined, loadLifecycleHost: async () => null,
				startReleaseServer: async () => "http://fixture.invalid",
				buildRelease: async version => {
					assert.equal(version, "1.0.0", "smoke must not build update versions");
					calls.push("build-v1"); return { metadata: { version } };
				},
				publishRelease: record("publish"), installInitialRelease: record("install"),
				probeInstalledApp: record("probe"), uninstallAndVerify: record("uninstall"),
			};
			const main = runInNewContext(`${lifecycleFunction("async function main()", "\nlet failure;")}\nmain`, environment);
			if (failedOperation) await assert.rejects(main(), new RegExp(`${failedOperation} failed`));
			else await main();
			assert.deepEqual(calls, ["prepare", "signer", "build-v1", ...(windowsHeadless ? ["publish"] : []),
				"install", "probe", ...(failedOperation === "probe" ? [] : ["uninstall"])]);
		}
	}
});

test("signed lifecycle verifies each build before tamper probes and cleans extracted trees even on failure", async t => {
	const pe = Buffer.alloc(128);
	pe.writeUInt16LE(0x5a4d, 0);
	pe.writeUInt32LE(80, 0x3c);
	pe.writeUInt32LE(0x00004550, 80);
	for (const scenario of ["initial", "headless", "later", "failure"]) {
		const temporaryRoot = project(t);
		const root = join(temporaryRoot, "release");
		const build = join(temporaryRoot, "build", "stable-win-arm64");
		const version = scenario === "later" ? "2.0.0" : "1.0.0";
		const headless = scenario === "headless";
		const actions = [];
		mkdirSync(root);
		mkdirSync(join(build, "App"), { recursive: true });
		for (const path of ["App/launcher.exe", "App-Setup.exe", "unsigned-staging.exe"]) writeFileSync(join(build, path), pe);
		for (const name of ["stable-win-arm64-update.json", "stable-win-arm64-App.tar.zst", "win-arm64-App.zip"]) {
			writeFileSync(join(root, name), "");
		}
		if (headless) writeFileSync(join(root, "win-arm64-App-Headless-Setup.exe"), pe);
		const inspect = runInNewContext(`${lifecycleFunction("async function inspectArtifacts(", "\nasync function publishRelease(")}\ninspectArtifacts`, {
			assert, basename, join, readdirSync, mkdirSync, rmSync, pathExists: existsSync, windowsSigningTargets,
			temporaryRoot, devkitRoot: temporaryRoot, systemTarBinary: () => "tar", executableSuffix: ".exe",
			CHANNEL: "stable", INITIAL_VERSION: "1.0.0", artifactAppName: "App", identifier: "app", windowsHeadless: headless,
			platform: { updatePlatform: "win", updateArch: "arm64", isInstaller: name => name.endsWith(".zip") },
			readJson: () => ({ schemaVersion: 1, identifier: "app", channel: "stable", platform: "win", arch: "arm64",
				hash: "abc", version, artifact: { file: "stable-win-arm64-App.tar.zst" } }),
			readCompressedTarIdentity() {}, inspectLifecycleChecksum: () => ({}),
			exactlyOne: values => { assert.equal(values.length, 1); return values[0]; },
			removeTreeWithRetry: path => rmSync(path, { recursive: true }),
			run: (_, args) => {
				if (args[0] === "decompress") writeFileSync(args[4], "");
				else writeFileSync(join(args[3], args[4] ?? "uninstall"), pe);
			},
			windowsTestSigner: {
				verifyGroups(groups) {
					actions.push("verify");
					assert.deepEqual(Array.from(groups, group => group.files.map(path => basename(path)).join(",")), [
						"launcher.exe,App-Setup.exe", ...(headless ? ["win-arm64-App-Headless-Setup.exe"] : []),
						"uninstall", "App-Setup.exe",
					]);
					for (const { files } of groups) for (const path of files) assert.ok(existsSync(path));
					if (scenario === "failure") throw new Error("signature rejected");
				},
				verifyTamperRejected(path) { assert.ok(existsSync(path)); actions.push(basename(path)); },
			},
		});
		const release = inspect(root, version, scenario, undefined, temporaryRoot);
		if (scenario === "failure") await assert.rejects(release, /signature rejected/);
		else await release;
		assert.deepEqual(actions, ["verify", ...(headless ? ["win-arm64-App-Headless-Setup.exe"] : []),
			...(["initial", "headless"].includes(scenario) ? ["App-Setup.exe"] : [])]);
		assert.equal(existsSync(join(temporaryRoot, `signed-artifacts-${scenario}`)), false);
	}
});

test("installed smoke probe requires matching version, clean exit and native profile identity", async () => {
	const id = "a".repeat(32);
	for (const scenario of ["direct", "managed", "wrong-version", "nonzero-exit", "signal-exit", "missing-identity"]) {
		let control;
		let removed = false;
		const waits = [];
		const environment = {
			assert, randomBytes: () => Buffer.from("12345678"), token: "test-token", identityProbePath: "/probe",
			writeFileSync(_path, value) { control = JSON.parse(value); },
			rmSync() { removed = true; },
			launchInstalledApp: () => ({ exitCode: scenario === "nonzero-exit" ? 23 : scenario === "signal-exit" ? null : 0,
				signalCode: scenario === "signal-exit" ? "SIGTERM" : null }),
			recordedEvents: () => [
				...(scenario === "missing-identity" ? [] : [{ event: "installation-identity", details: { installationId: id, insightsId: null } }]),
				{ event: "installation-probed", pid: 99, version: scenario === "wrong-version" ? "2.0.0" : "1.0.0",
					details: { probeToken: control.probeToken } },
			],
			waitFor: async (description, predicate, limit) => {
				waits.push([description, limit]);
				const value = await predicate();
				assert.ok(value, `probe did not complete: ${description}`); return value;
			},
			process: { kill() { throw Object.assign(new Error("exited"), { code: "ESRCH" }); } },
			focus: "install-uninstall", lifecycleHost: scenario === "managed" ? {} : null,
			installationId: undefined, assertLifecycleInstallation, assertLifecycleProfile,
		};
		const probe = runInNewContext(`${lifecycleFunction("async function probeInstalledApp(release)", "\nasync function finishManagedRelaunch")}\nprobeInstalledApp`, environment);
		if (scenario === "direct") {
			assert.equal(await probe({ metadata: { version: "1.0.0" } }), id);
			assert.deepEqual(waits, [["installed profile probe", undefined], ["installed profile probe exit", 30_000],
				["installed profile probe launcher exit", 30_000]]);
		} else {
			const expected = scenario === "managed" ? /Insights/ : scenario === "wrong-version" ? /installed release/
				: scenario === "missing-identity" ? /installation ID/ : /exit successfully/;
			await assert.rejects(probe({ metadata: { version: "1.0.0" } }), expected);
		}
		assert.equal(removed, true, `probe control must be cleaned after ${scenario}`);
	}
});

test("Windows headless lifecycle requires signing and preserves shared runner options", () => {
	const windows = { platform: "win32", environment: {} };
	assert.deepEqual(parseWindowsLifecycleMode(["--focus=full"], windows), { signing: false, headless: false, args: ["--focus=full"] });
	assert.deepEqual(parseWindowsLifecycleMode(["--windows-signing", "--windows-headless", "--focus=update"], windows),
		{ signing: true, headless: true, args: ["--focus=update"] });
	assert.deepEqual(parseWindowsLifecycleMode([], { platform: "win32", environment: {
		ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING: "1", ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS: "1",
	} }), { signing: true, headless: true, args: [] });
	assert.throws(() => parseWindowsLifecycleMode(["--windows-headless"], windows), /requires --windows-signing/);
	assert.throws(() => parseWindowsLifecycleMode([], { platform: "win32", environment: { ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS: "1" } }), /requires --windows-signing/);
	for (const platform of ["darwin", "linux"]) {
		assert.throws(() => parseWindowsLifecycleMode(["--windows-signing"], { platform, environment: {} }), /require Windows/);
		assert.throws(() => parseWindowsLifecycleMode(["--windows-signing", "--windows-headless"], { platform, environment: {} }), /require Windows/);
	}
	assert.throws(() => parseWindowsLifecycleMode(["--windows-signing", "--windows-headless"], { platform: "win32", environment: {
		ELECTROBUN_UPDATER_E2E_HOST_ADAPTER: "./managed-host.mjs",
	} }), /requires the direct release host/);
});

async function waitForCommandOutput(record, timeout = 10_000) {
	assert.ok(record, "command must retain its live output record");
	const deadline = Date.now() + timeout;
	while (!record.outputClosed && Date.now() < deadline) await new Promise(resolve => setTimeout(resolve, 10));
	assert.equal(record.outputClosed, true, "command pipes did not close within the diagnostic deadline");
}

test("delegated command output remains visible after its parent exits without waiting for inherited pipes", { timeout: 30_000 }, async (t) => {
	const root = mkdtempSync(join(tmpdir(), "updater-lifecycle-delegation-"));
	const gate = join(root, "manager-can-finish");
	const ready = join(root, "manager-ready");
	const descendantPath = join(root, "manager.cjs");
	const parentPath = join(root, "launcher.cjs");
	let record;
	// Release and drain the descendant before removing its gate, including when
	// a failed assertion or command timeout interrupts the normal test path.
	t.after(async () => {
		writeFileSync(gate, "finish");
		try { if (record) await waitForCommandOutput(record, 15_000); }
		finally { rmSync(root, { recursive: true, force: true }); }
	});
	writeFileSync(descendantPath, `
		const fs = require('node:fs');
		const [gate, ready] = process.argv.slice(2);
		fs.writeFileSync(ready, String(process.pid));
		const poll = setInterval(() => {
			if (!fs.existsSync(gate)) return;
			clearInterval(poll);
			process.stderr.write('delayed manager failure\\n', () => process.exit(0));
		}, 10);
		setTimeout(() => process.exit(2), 15000).unref();
	`);
	// libuv puts non-detached Windows children in a kill-on-parent-exit job.
	// The real native launcher creates no such job: detach only this synthetic
	// Node manager so it models native delegation while retaining the same pipes.
	writeFileSync(parentPath, `
		const fs = require('node:fs');
		const [descendant, gate, ready] = process.argv.slice(2);
		const manager = require('node:child_process').spawn(process.execPath, [descendant, gate, ready], {
			stdio: ['ignore', 'inherit', 'inherit'], windowsHide: true, detached: true,
		});
		manager.on('error', error => { console.error(error); process.exit(1); });
		manager.unref();
		const poll = setInterval(() => {
			if (!fs.existsSync(ready)) return;
			clearInterval(poll);
			process.exit(0);
		}, 10);
		setTimeout(() => { console.error('manager did not become ready'); process.exit(3); }, 8000).unref();
	`);
	let echoed = "";
	try {
		record = await runLifecycleCommand(process.execPath, [parentPath, descendantPath, gate, ready], {
			cwd: root, env: process.env, label: "delegating launcher", timeout: 10_000,
			echo: true, output: { stdout: { write() {} }, stderr: { write(chunk) { echoed += chunk.toString(); } } },
		});
	} catch (error) {
		record = error.commandResult;
		throw error;
	}
	assert.equal(record.exitCode, 0);
	assert.equal(existsSync(ready), true, `manager never became ready: ${record.stderr}`);
	assert.equal(record.outputClosed, false, `launcher exit must not wait for its delegated manager's pipes: ${record.stderr}`);
	assert.equal(record.stderr, "");
	writeFileSync(gate, "finish");
	await waitForCommandOutput(record);
	assert.equal(record.stderr, "delayed manager failure\n");
	assert.equal(echoed, record.stderr, "late manager errors must reach the retained CI log");
	assert.equal(JSON.parse(JSON.stringify(record)).stderr, record.stderr, "failure snapshots must include late output");
});

test("lifecycle command diagnostics bound captured output and retain nonzero exit failures", async () => {
	const record = await runLifecycleCommand(process.execPath, ["-e", "process.stderr.write('x'.repeat(8192) + 'end')"], {
		cwd: process.cwd(), env: process.env, label: "bounded output", timeout: 10_000, maxOutputBytes: 64,
	});
	await waitForCommandOutput(record);
	assert.equal(Buffer.byteLength(record.stderr), 64);
	assert.ok(record.stderr.endsWith("end"));
	let failedRecord;
	await assert.rejects(runLifecycleCommand(process.execPath, ["-e", "process.stderr.write('manager failed'); process.exitCode = 7"], {
		cwd: process.cwd(), env: process.env, label: "failed manager", timeout: 10_000,
	}), error => {
		assert.match(error.message, /failed manager failed \(7\):/);
		assert.equal(error.commandResult.exitCode, 7);
		failedRecord = error.commandResult;
		return true;
	});
	await waitForCommandOutput(failedRecord);
	assert.equal(failedRecord.stderr, "manager failed");
	await assert.rejects(runLifecycleCommand(process.execPath, ["-e", "setInterval(() => {}, 1000)"], {
		cwd: process.cwd(), env: process.env, label: "stalled manager", timeout: 100,
	}), error => {
		assert.match(error.message, /stalled manager timed out after 100ms/);
		assert.equal(typeof error.commandResult.pid, "number");
		return true;
	});
});

test("uninstall snapshots bound breadth and depth, preserve missing roots, and never follow links", (t) => {
	const root = project(t);
	const outside = project(t);
	writeFileSync(join(outside, "private-data"), "must never be read");
	symlinkSync(outside, join(root, "linked-profile"), process.platform === "win32" ? "junction" : "dir");
	mkdirSync(join(root, "src", "nested"));
	writeFileSync(join(root, "src", "nested", "hidden-by-depth"), "data");
	const snapshot = snapshotLifecycleTree(root, { maxDepth: 1 });
	assert.equal(snapshot.truncated, true);
	assert.ok(snapshot.entries.some(entry => entry.path === "linked-profile" && entry.kind === "symlink"));
	assert.equal(snapshot.entries.some(entry => /private-data|hidden-by-depth|nested/.test(entry.path)), false);
	for (let i = 0; i < 20; i++) writeFileSync(join(root, `file-${i}`), "data");
	const bounded = snapshotLifecycleTree(root, { maxEntries: 5 });
	assert.equal(bounded.entries.length, 5);
	assert.equal(bounded.truncated, true);
	assert.deepEqual(snapshotLifecycleTree(join(root, "removed")).entries, [{ path: ".", error: "ENOENT" }]);
});

test("native fixture event logging appends records with the platform's real file APIs", () => {
	const packageRoot = fileURLToPath(new URL("../", import.meta.url));
	const vendoredZig = join(packageRoot, "vendors", "zig", process.platform === "win32" ? "zig.exe" : "zig");
	const zig = process.env.ZIG_BINARY || (existsSync(vendoredZig) ? vendoredZig : "zig");
	const result = spawnSync(zig, ["test", "test-apps/updater-lifecycle-native/src/zig/fixture_io.zig", "-lc"], {
		cwd: packageRoot, encoding: "utf8", timeout: 300_000, windowsHide: true,
	});
	assert.ifError(result.error);
	assert.equal(result.status, 0, `Native fixture event logging failed: ${result.stdout}${result.stderr}`);
});

test("existing invocations select Bun and preserve arguments for the focus parser", () => {
	for (const args of [[], ["--focus=full"], ["--help"], ["--unknown"]]) {
		Object.freeze(args);
		const selected = parseUpdaterLifecycleBackend(args);
		assert.equal(selected.backend, "bun");
		assert.deepEqual(selected.args, args);
		assert.notEqual(selected.args, args, "selection must not reuse the caller's argument array");
	}
});

test("explicit fixture selection leaves remaining arguments in their original order", () => {
	for (const backend of ["bun", "cottontail", "zig"]) {
		const args = Object.freeze(["--focus=install", `--backend=${backend}`, "--focus=full"]);
		assert.deepEqual(parseUpdaterLifecycleBackend(args), {
			backend,
			args: ["--focus=install", "--focus=full"],
		});
		assert.deepEqual(args, ["--focus=install", `--backend=${backend}`, "--focus=full"]);
	}
});

test("invalid or duplicate backend selection fails before choosing a fixture", () => {
	for (const args of [
		["--backend"],
		["--backend", "zig"],
		["--backend="],
		["--backend=go"],
		["--backend=../updater-lifecycle"],
		["--backend=constructor"],
		["--backend=bun", "--backend=bun"],
		["--backend=zig", "--backend=bun"],
	]) {
		assert.throws(() => parseUpdaterLifecycleBackend(args), /backend/);
	}
});

test("expanded lifecycle is explicit, macOS-only, and composes with backend and focus selection", () => {
	const args = Object.freeze(["--focus=update", "--macos-expanded", "--backend=zig"]);
	const backend = parseUpdaterLifecycleBackend(args);
	assert.equal(backend.backend, "zig");
	assert.deepEqual(parseMacosExpandedMode(backend.args, "darwin"), { expanded: true, args: ["--focus=update"] });
	for (const platform of ["darwin", "win32", "linux"]) {
		assert.deepEqual(parseMacosExpandedMode(["--focus=full"], platform), { expanded: false, args: ["--focus=full"] });
	}
	for (const platform of ["win32", "linux"]) assert.throws(() => parseMacosExpandedMode(["--macos-expanded"], platform), /requires macOS/);
	assert.throws(() => parseMacosExpandedMode(["--macos-expanded", "--macos-expanded"], "darwin"), /only once/);
	assert.throws(() => parseMacosExpandedMode(["--macos-expanded=false"], "darwin"), /without a value/);
	assert.deepEqual(args, ["--focus=update", "--macos-expanded", "--backend=zig"]);
	const ordinary = expandedLifecycleUpdatePlan(false);
	assert.equal(ordinary.first.expectedDownloadPath, "patch");
	assert.equal(ordinary.second.expectedDownloadPath, "full");
	assert.deepEqual(ordinary.publishFinal, { includePatch: false, includeIntegrity: false });
	const expanded = expandedLifecycleUpdatePlan(true);
	assert.equal(expanded.first.expectedDownloadPath, "full");
	assert.equal(expanded.first.expectsBaseline, false);
	assert.equal(expanded.second.expectedDownloadPath, "patch");
	assert.equal(expanded.second.expectedChecksumStatus, 200);
	assert.deepEqual(expanded.publishFinal, {}, "the second update must publish its patch and exact checksum");
});

test("expanded bundle fingerprints detect same-length edits and executable mode changes", (t) => {
	const original = project(t);
	const copied = project(t);
	const executable = join(original, "src", "launcher");
	writeFileSync(executable, "signed payload A");
	chmodSync(executable, 0o755);
	cpSync(original, copied, { recursive: true });
	const baseline = snapshotMacosBundle(original);
	assert.deepEqual(snapshotMacosBundle(copied), baseline);
	writeFileSync(join(copied, "src", "launcher"), "signed payload B");
	assert.notDeepEqual(snapshotMacosBundle(copied), baseline, "equal-length post-sign mutation must be detected");
	writeFileSync(join(copied, "src", "launcher"), "signed payload A");
	assert.deepEqual(snapshotMacosBundle(copied), baseline);
	mkdirSync(join(copied, ".cottontail-tmp", "run"), { recursive: true });
	assert.notDeepEqual(snapshotMacosBundle(copied), baseline, "a runtime scratch directory must invalidate an unchanged-bundle assertion");
	rmSync(join(copied, ".cottontail-tmp"), { recursive: true });
	assert.deepEqual(snapshotMacosBundle(copied), baseline);
	if (process.platform !== "win32") {
		chmodSync(join(copied, "src", "launcher"), 0o644);
		assert.notDeepEqual(snapshotMacosBundle(copied), baseline, "a launcher losing execute permission must be detected");
	}
});

test("expanded bundle fingerprints retain link identity without reading outside the bundle", (t) => {
	const root = project(t);
	const outside = project(t);
	writeFileSync(join(outside, "unrelated"), "original");
	const link = join(root, "framework-link");
	symlinkSync(outside, link, process.platform === "win32" ? "junction" : "dir");
	const snapshot = snapshotMacosBundle(root);
	assert.equal(snapshot.some(entry => entry.path.includes("unrelated")), false);
	writeFileSync(join(outside, "unrelated"), "changed externally");
	assert.deepEqual(snapshotMacosBundle(root), snapshot);
	unlinkSync(link);
	symlinkSync(join(outside, "missing"), link, process.platform === "win32" ? "junction" : "dir");
	assert.notDeepEqual(snapshotMacosBundle(root), snapshot, "even a dangling framework link must retain its exact target");
});

test("expanded postWrap hook writes the release marker into the actual bundle", async (t) => {
	const root = project(t);
	const bundle = join(root, "App with spaces.app");
	const resources = join(bundle, "Contents", "Resources");
	mkdirSync(resources, { recursive: true });
	const previous = process.env.ELECTROBUN_WRAPPER_BUNDLE_PATH;
	t.after(() => {
		if (previous === undefined) delete process.env.ELECTROBUN_WRAPPER_BUNDLE_PATH;
		else process.env.ELECTROBUN_WRAPPER_BUNDLE_PATH = previous;
	});
	const hook = writeExpandedPostWrapHook(root, "3.0.0");
	delete process.env.ELECTROBUN_WRAPPER_BUNDLE_PATH;
	await assert.rejects(import(`${pathToFileURL(hook).href}?missing`), /bundle path missing/);
	process.env.ELECTROBUN_WRAPPER_BUNDLE_PATH = bundle;
	await import(`${pathToFileURL(hook).href}?configured`);
	assert.equal(readFileSync(join(resources, "expanded-post-wrap.txt"), "utf8"), "3.0.0\n");
	assert.equal(existsSync(join(root, "expanded-post-wrap.txt")), false);
});

test("all lifecycle backends opt into signed expanded output and postWrap only for the requested mode", async (t) => {
	const values = {
		ELECTROBUN_UPDATER_E2E_VERSION: "1.0.0",
		ELECTROBUN_UPDATER_E2E_NAME: "ExpandedLifecycleFixture",
		ELECTROBUN_UPDATER_E2E_IDENTIFIER: "dev.example.expanded-lifecycle",
		ELECTROBUN_UPDATER_E2E_BASE_URL: "http://127.0.0.1:8787/static",
		ELECTROBUN_UPDATER_E2E_MANAGED_APP_ID: undefined,
		ELECTROBUN_UPDATER_E2E_MANAGED_API_URL: undefined,
		ELECTROBUN_UPDATER_E2E_INSIGHTS: undefined,
		ELECTROBUN_UPDATER_E2E_MACOS_EXPANDED: undefined,
		ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS: undefined,
		ELECTROBUN_UPDATER_E2E_BACKEND: undefined,
		ELECTROBUN_UPDATER_E2E_WITNESS: undefined,
	};
	const previous = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
	const apply = record => {
		for (const [key, value] of Object.entries(record)) {
			if (value === undefined) delete process.env[key];
			else process.env[key] = value;
		}
	};
	t.after(() => apply(previous));
	for (const backend of ["bun", "cottontail", "zig"]) {
		for (const expanded of [false, true]) {
			const witness = backend === "bun" ? "witness" : undefined;
			apply({ ...values, ELECTROBUN_UPDATER_E2E_MACOS_EXPANDED: expanded ? "1" : "0",
				ELECTROBUN_UPDATER_E2E_BACKEND: backend, ELECTROBUN_UPDATER_E2E_WITNESS: witness });
			const fixture = updaterLifecycleFixturePath(fileURLToPath(new URL("../", import.meta.url)), backend);
			const url = pathToFileURL(join(fixture, "electrobun.config.ts"));
			url.search = `?expanded-contract-${backend}-${expanded}`;
			const config = (await import(url.href)).default;
			assert.equal(config.build.mainProcess, backend);
			assert.deepEqual(config.build.sidecars, witness ? { witness: { root: "src", binary: witness } } : undefined);
			if (backend !== "zig") {
				assert.equal(config.build[backend].entrypoint, "src/bun/index.ts", "both JS runtimes must execute the same lifecycle assertions");
				assert.equal(config.build.cottontail.version, undefined, "Hutch must select the devkit's app pin instead of a config-engine override");
			}
			assert.equal(config.build.mac.codesign, expanded);
			assert.equal(config.build.mac.bundleMode, expanded ? "expanded" : undefined);
			assert.equal(config.build.mac.notarize, false, "this suite checks integrity with ad-hoc signatures");
			assert.equal(config.build.mac.createDmg, true);
			assert.deepEqual(config.scripts, expanded ? { postWrap: "src/post-wrap.ts" } : undefined);
		}
	}
});

test("both lifecycle fixtures emit signed headless installers only when requested", async (t) => {
	const values = {
		ELECTROBUN_UPDATER_E2E_VERSION: "1.0.0",
		ELECTROBUN_UPDATER_E2E_NAME: "SignedHeadlessFixture",
		ELECTROBUN_UPDATER_E2E_IDENTIFIER: "dev.example.signed-headless",
		ELECTROBUN_UPDATER_E2E_BASE_URL: "http://127.0.0.1:8787",
		ELECTROBUN_UPDATER_E2E_MANAGED_APP_ID: undefined,
		ELECTROBUN_UPDATER_E2E_MANAGED_API_URL: undefined,
		ELECTROBUN_UPDATER_E2E_INSIGHTS: undefined,
		ELECTROBUN_UPDATER_E2E_MACOS_EXPANDED: undefined,
		ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS: undefined,
		ELECTROBUN_UPDATER_E2E_SIGNING_THUMBPRINT: "0123456789ABCDEF0123456789ABCDEF01234567",
		ELECTROBUN_UPDATER_E2E_BACKEND: undefined,
	};
	const previous = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
	const apply = record => {
		for (const [key, value] of Object.entries(record)) {
			if (value === undefined) delete process.env[key];
			else process.env[key] = value;
		}
	};
	t.after(() => apply(previous));
	for (const backend of ["bun", "zig"]) {
		for (const headless of [false, true]) {
			apply({ ...values, ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS: headless ? "1" : "0", ELECTROBUN_UPDATER_E2E_BACKEND: backend });
			const fixture = updaterLifecycleFixturePath(fileURLToPath(new URL("../", import.meta.url)), backend);
			const url = pathToFileURL(join(fixture, "electrobun.config.ts"));
			url.search = `?headless-contract-${backend}-${headless}`;
			const config = (await import(url.href)).default;
			assert.equal(config.build.win.codesign, true);
			assert.equal(config.build.win.signing.provider, "certificateStore");
			assert.equal(config.build.win.signing.certificateThumbprint, values.ELECTROBUN_UPDATER_E2E_SIGNING_THUMBPRINT);
			assert.equal(config.build.win.signing.timestampServer, false);
			assert.deepEqual(config.release, {
				baseUrl: values.ELECTROBUN_UPDATER_E2E_BASE_URL, generatePatch: true,
				...(headless ? { headlessInstaller: { enabled: true, defaults: { signingFixture: { version: "1.0.0" } } } } : {}),
			});
		}
	}
});

test("fixture paths use only the established Bun and native project directories", () => {
	const root = join(tmpdir(), "package with spaces");
	assert.equal(updaterLifecycleFixturePath(root, "bun"), join(root, "test-apps", "updater-lifecycle"));
	assert.equal(updaterLifecycleFixturePath(root, "cottontail"), join(root, "test-apps", "updater-lifecycle"));
	assert.equal(updaterLifecycleFixturePath(root, "zig"), join(root, "test-apps", "updater-lifecycle-native"));
	assert.throws(() => updaterLifecycleFixturePath(root, "../unrelated"), /unsupported.*backend/);
});

function project(t) {
	const root = mkdtempSync(join(tmpdir(), "updater-lifecycle-control-"));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	mkdirSync(join(root, "src"));
	return root;
}

const control = Object.freeze({
	runToken: "fixture-token",
	identifier: "dev.example.updater-lifecycle.fixture",
	builtVersion: "1.0.0",
	channelRoot: "C:\\Profile with spaces\\App\"quoted\"",
	managedServices: true,
});

test("Bun control generation retains the existing TypeScript module byte for byte", (t) => {
	const root = project(t);
	const path = writeUpdaterLifecycleControl(root, "bun", control);
	assert.equal(path, join(root, "src", "control.ts"));
	assert.equal(readFileSync(path, "utf8"), `export const control = ${JSON.stringify(control, null, 2)} as const;\n`);
	assert.equal(existsSync(join(root, "src", "control.json")), false);
});

test("Cottontail uses the shared TypeScript fixture and the devkit application runtime pin", async (t) => {
	const root = project(t);
	const manifest = {
		toolchains: {
			cottontail: { defaultVersion: "0.7.8" },
			hutch: { cottontail: "0.7.3" },
		},
	};
	const runtime = updaterLifecycleRuntimeControl("cottontail", manifest);
	assert.deepEqual(runtime, { mainProcess: "cottontail", runtimeVersion: "0.7.8" });
	const path = writeUpdaterLifecycleControl(root, "cottontail", { ...control, ...runtime });
	assert.equal(path, join(root, "src", "control.ts"));
	const generated = (await import(pathToFileURL(path).href)).control;
	assert.deepEqual(generated, { ...control, ...runtime }, "Cottontail control must be a loadable TS module, not bare JSON");
	assert.equal(existsSync(join(root, "src", "control.json")), false);
	assert.deepEqual(updaterLifecycleRuntimeControl("bun", {}), { mainProcess: "bun" });
	assert.deepEqual(updaterLifecycleRuntimeControl("zig", {}), {});
	assert.throws(() => updaterLifecycleRuntimeControl("cottontail", { toolchains: { hutch: manifest.toolchains.hutch } }), /application runtime version/);
	assert.throws(() => updaterLifecycleRuntimeControl("cottontail", { toolchains: { cottontail: { defaultVersion: "" } } }), /application runtime version/);
	assert.throws(() => updaterLifecycleRuntimeControl("constructor", manifest), /unsupported.*backend/);
});

test("JavaScript lifecycle verifies Cottontail identity before its Bun compatibility version", async () => {
	const { assertLifecycleRuntime } = await import("../test-apps/updater-lifecycle/src/runtime.ts");
	const cottontail = { cottontail: "0.7.8", bun: "1.3.8" };
	assert.deepEqual(assertLifecycleRuntime("cottontail", "0.7.8", cottontail), {
		mainProcess: "cottontail", runtimeVersion: "0.7.8",
	});
	assert.deepEqual(assertLifecycleRuntime("bun", undefined, { bun: "1.3.8" }), {
		mainProcess: "bun", runtimeVersion: "1.3.8",
	});
	assert.throws(() => assertLifecycleRuntime("bun", undefined, cottontail), /expected bun, running cottontail/);
	assert.throws(() => assertLifecycleRuntime("cottontail", "0.7.8", { bun: "1.3.8" }), /expected cottontail, running bun/);
	assert.throws(() => assertLifecycleRuntime("cottontail", "0.7.8", { cottontail: "0.7.3", bun: "1.3.8" }), /expected cottontail 0.7.8, running 0.7.3/);
	assert.throws(() => assertLifecycleRuntime("bun", undefined, { node: "24.1.0" }), /running unknown/);
});

test("Cottontail launches cannot inherit a host scratch override that masks bundle mutation", () => {
	const original = Object.freeze({ PATH: "/test/bin", COTTONTAIL_TMP_DIR: "/host/override", KEEP: "value" });
	assert.deepEqual(updaterLifecycleLaunchEnvironment("cottontail", original), { PATH: "/test/bin", KEEP: "value" });
	assert.equal(original.COTTONTAIL_TMP_DIR, "/host/override", "selection must not alter the process or build environment");
	for (const backend of ["bun", "zig"]) {
		const selected = updaterLifecycleLaunchEnvironment(backend, original);
		assert.deepEqual(selected, original);
		assert.notEqual(selected, original);
	}
	assert.throws(() => updaterLifecycleLaunchEnvironment("constructor", original), /unsupported.*backend/);
});

test("native control generation preserves the same data as plain bundled JSON", (t) => {
	const root = project(t);
	const path = writeUpdaterLifecycleControl(root, "zig", control);
	assert.equal(path, join(root, "src", "control.json"));
	const contents = readFileSync(path, "utf8");
	assert.equal(contents, `${JSON.stringify(control, null, 2)}\n`);
	assert.deepEqual(JSON.parse(contents), control);
	assert.equal(existsSync(join(root, "src", "control.ts")), false);
});

test("invalid control backend cannot write into the fixture project", (t) => {
	const root = project(t);
	assert.throws(() => writeUpdaterLifecycleControl(root, "constructor", control), /unsupported.*backend/);
	assert.equal(existsSync(join(root, "src", "control.ts")), false);
	assert.equal(existsSync(join(root, "src", "control.json")), false);
});

test("the selected native fixture bundles generated JSON and keeps hosting separate from Insights", async (t) => {
	const values = {
		ELECTROBUN_UPDATER_E2E_VERSION: "1.0.0",
		ELECTROBUN_UPDATER_E2E_NAME: "NativeLifecycleFixture",
		ELECTROBUN_UPDATER_E2E_IDENTIFIER: "dev.example.native-lifecycle",
		ELECTROBUN_UPDATER_E2E_BASE_URL: "http://127.0.0.1:8787/static",
		ELECTROBUN_UPDATER_E2E_MANAGED_APP_ID: undefined,
		ELECTROBUN_UPDATER_E2E_MANAGED_API_URL: undefined,
		ELECTROBUN_UPDATER_E2E_INSIGHTS: undefined,
		ELECTROBUN_UPDATER_E2E_MACOS_EXPANDED: undefined,
		ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS: undefined,
		ELECTROBUN_UPDATER_E2E_BACKEND: undefined,
	};
	const previous = Object.fromEntries(Object.keys(values).map(key => [key, process.env[key]]));
	const apply = record => {
		for (const [key, value] of Object.entries(record)) {
			if (value === undefined) delete process.env[key];
			else process.env[key] = value;
		}
	};
	t.after(() => apply(previous));
	apply(values);

	const selected = parseUpdaterLifecycleBackend(["--backend=zig", "--focus=full"]);
	const fixture = updaterLifecycleFixturePath(fileURLToPath(new URL("../", import.meta.url)), selected.backend);
	const config = async suffix => {
		const url = pathToFileURL(join(fixture, "electrobun.config.ts"));
		url.search = `?native-fixture-${suffix}`;
		return (await import(url.href)).default;
	};
	const ordinary = await config("ordinary");
	assert.equal(ordinary.build.mainProcess, "zig");
	assert.equal(ordinary.build.bun, undefined, "the installed native fixture must not contain a Bun main process");
	assert.deepEqual(ordinary.release, { baseUrl: values.ELECTROBUN_UPDATER_E2E_BASE_URL, generatePatch: true });
	assert.equal(ordinary.insights, undefined);
	const root = project(t);
	const controlPath = writeUpdaterLifecycleControl(root, selected.backend, control);
	const copyKey = relative(root, controlPath).split("\\").join("/");
	assert.equal(ordinary.build.copy[copyKey], "updater-lifecycle-control.json",
		"the generated native control file must be copied into the installed Resources/app folder");
	assert.deepEqual(JSON.parse(readFileSync(controlPath, "utf8")), control);
	assert.equal(existsSync(join(root, "src", "control.ts")), false);

	apply({
		ELECTROBUN_UPDATER_E2E_BASE_URL: undefined,
		ELECTROBUN_UPDATER_E2E_MANAGED_APP_ID: "app_native_fixture",
		ELECTROBUN_UPDATER_E2E_MANAGED_API_URL: "http://127.0.0.1:9123",
	});
	const managed = await config("managed");
	assert.deepEqual(managed.release, {
		managed: { appId: "app_native_fixture", apiUrl: "http://127.0.0.1:9123" }, generatePatch: true,
	});
	assert.equal(managed.insights, undefined, "managed hosting alone does not opt into Insights");
	apply({ ELECTROBUN_UPDATER_E2E_INSIGHTS: "1" });
	const measured = await config("measured");
	assert.deepEqual(measured.insights, { appId: "app_native_fixture", apiUrl: "http://127.0.0.1:9123", enabled: true });
	assert.deepEqual(measured.release, managed.release, "Insights opt-in does not change update routing");

	for (const [index, incomplete] of [
		{ ELECTROBUN_UPDATER_E2E_MANAGED_APP_ID: "app_native_fixture" },
		{ ELECTROBUN_UPDATER_E2E_MANAGED_API_URL: "http://127.0.0.1:9123" },
		{ ELECTROBUN_UPDATER_E2E_INSIGHTS: "1" },
	].entries()) {
		apply({ ...values, ...incomplete });
		await assert.rejects(config(`incomplete-${index}`), /both an app ID and an explicit test API URL/);
	}
});
