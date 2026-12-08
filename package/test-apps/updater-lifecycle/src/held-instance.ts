import { existsSync, readFileSync, realpathSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { Utils } from "electrobun/bun";
import { control } from "./control";

const normalize = (path: string) => realpathSync.native(path).replaceAll("\\", "/").toLowerCase();

/** Keep a real installed runtime and its launcher alive without starting an update. */
export async function holdRequestedInstance({
	appendEvent,
	writeJsonAtomically,
}: {
	appendEvent: (event: string, version?: string, details?: unknown) => void;
	writeJsonAtomically: (path: string, value: unknown) => void;
}): Promise<boolean> {
	const token = process.env.ELECTROBUN_UPDATER_E2E_HOLD_INSTANCE;
	if (token === undefined) return false;
	if (process.platform !== "win32" || token !== control.runToken) {
		throw new Error("Invalid Windows held-instance request");
	}
	const launcherPid = Number(process.env.ELECTROBUN_LAUNCHER_PID);
	if (!Number.isSafeInteger(launcherPid) || launcherPid <= 0 || launcherPid === process.pid) {
		throw new Error("Held instance was not started by a real launcher");
	}
	const bundlePath = resolve(dirname(process.execPath), "..");
	if (normalize(bundlePath) !== normalize(control.appBundlePath)) {
		throw new Error("Held instance is outside the isolated installed application");
	}
	const metadata = JSON.parse(readFileSync(join(bundlePath, "Resources", "version.json"), "utf8"));
	if (metadata.identifier !== control.identifier || metadata.channel !== control.channel ||
		metadata.version !== control.builtVersion || typeof metadata.hash !== "string") {
		throw new Error("Held instance has an unexpected installed identity");
	}
	const readyPath = join(control.signalDirectory, `held-instance-${launcherPid}.ready.json`);
	const releasePath = join(control.signalDirectory, `held-instance-${launcherPid}.release.json`);
	const ready = {
		runToken: token,
		pid: process.pid,
		launcherPid,
		executablePath: process.execPath,
		appBundlePath: bundlePath,
		hash: metadata.hash,
		version: metadata.version,
	};
	appendEvent("extra-instance-ready", metadata.version, ready);
	writeJsonAtomically(readyPath, ready);
	if (!Number.isSafeInteger(control.windowsFixtureLifetimeMs) || control.windowsFixtureLifetimeMs < 10_000) {
		throw new Error("Invalid held-instance lifetime");
	}
	const deadline = Date.now() + control.windowsFixtureLifetimeMs;
	for (;;) {
		if (existsSync(releasePath)) {
			const request = JSON.parse(readFileSync(releasePath, "utf8"));
			const targetsRuntime = request.pid === process.pid ||
				(request.cancelStartup === true && request.pid === undefined);
			if (request.runToken !== token || !targetsRuntime || request.launcherPid !== launcherPid) {
				throw new Error("Held instance received a mismatched release request");
			}
			break;
		}
		if (Date.now() >= deadline) throw new Error("Windows held instance exceeded its test lifetime");
		await new Promise(resolvePromise => setTimeout(resolvePromise, 50));
	}
	appendEvent("extra-instance-released", metadata.version, ready);
	Utils.quit(0);
	return true;
}
