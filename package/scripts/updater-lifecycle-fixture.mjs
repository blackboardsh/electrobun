import { writeFileSync } from "node:fs";
import { join } from "node:path";

const fixtures = Object.freeze({
	bun: { directory: "updater-lifecycle", control: "control.ts" },
	cottontail: { directory: "updater-lifecycle", control: "control.ts" },
	zig: { directory: "updater-lifecycle-native", control: "control.json" },
});

function fixtureFor(backend) {
	if (!Object.hasOwn(fixtures, backend)) {
		throw new Error(`unsupported updater lifecycle backend: ${backend}; expected bun, cottontail, or zig`);
	}
	return fixtures[backend];
}

/** Remove only the fixture selector, preserving the existing focus parser. */
export function parseUpdaterLifecycleBackend(args) {
	let backend = "bun";
	let selected = false;
	const remaining = [];
	for (const arg of args) {
		if (arg === "--backend") {
			throw new Error("updater lifecycle backend requires --backend=bun|cottontail|zig");
		}
		if (!arg.startsWith("--backend=")) {
			remaining.push(arg);
			continue;
		}
		if (selected) throw new Error("updater lifecycle backend must be selected only once");
		backend = arg.slice("--backend=".length);
		fixtureFor(backend);
		selected = true;
	}
	return { backend, args: remaining };
}

/** Headless coverage deliberately exercises the signed, direct-hosted installer. */
export function parseWindowsLifecycleMode(args, { platform = process.platform, environment = process.env } = {}) {
	const signing = args.includes("--windows-signing") || environment.ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING === "1";
	const headless = args.includes("--windows-headless") || environment.ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS === "1";
	if ((signing || headless) && platform !== "win32") throw new Error("--windows-signing and --windows-headless require Windows");
	if (headless && !signing) throw new Error("--windows-headless requires --windows-signing or ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING=1");
	if (headless && environment.ELECTROBUN_UPDATER_E2E_HOST_ADAPTER) throw new Error("--windows-headless requires the direct release host, not a managed host adapter");
	return { signing, headless, args: args.filter(arg => arg !== "--windows-signing" && arg !== "--windows-headless") };
}

export function updaterLifecycleFixturePath(packageRoot, backend) {
	return join(packageRoot, "test-apps", fixtureFor(backend).directory);
}

/** Controls are generated only inside the runner's private fixture copy. */
export function writeUpdaterLifecycleControl(projectRoot, backend, control) {
	const path = join(projectRoot, "src", fixtureFor(backend).control);
	const json = JSON.stringify(control, null, 2);
	writeFileSync(path, backend === "zig" ? `${json}\n` : `export const control = ${json} as const;\n`, "utf8");
	return path;
}

/** The application runtime pin is independent of Hutch's config engine. */
export function updaterLifecycleRuntimeControl(backend, manifest) {
	fixtureFor(backend);
	if (backend === "zig") return {};
	if (backend === "bun") return { mainProcess: "bun" };
	const runtimeVersion = manifest.toolchains?.cottontail?.defaultVersion;
	if (typeof runtimeVersion !== "string" || runtimeVersion.length === 0) {
		throw new Error("Cottontail lifecycle requires the devkit's application runtime version");
	}
	return { mainProcess: "cottontail", runtimeVersion };
}

/** Exercise the launcher's default scratch directory without a host override. */
export function updaterLifecycleLaunchEnvironment(backend, environment) {
	fixtureFor(backend);
	const selected = { ...environment };
	if (backend === "cottontail") delete selected.COTTONTAIL_TMP_DIR;
	return selected;
}
