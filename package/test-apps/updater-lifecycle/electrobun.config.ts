const requiredEnvironment = (name: string): string => {
	const value = process.env[name];
	if (!value) throw new Error(`${name} is required`);
	return value;
};

const macosExpanded = process.env.ELECTROBUN_UPDATER_E2E_MACOS_EXPANDED === "1";
const mainProcess = process.env.ELECTROBUN_UPDATER_E2E_BACKEND || "bun";
if (mainProcess !== "bun" && mainProcess !== "cottontail") {
	throw new Error("JavaScript lifecycle fixture requires the bun or cottontail backend");
}
const version = requiredEnvironment("ELECTROBUN_UPDATER_E2E_VERSION");
const appName = requiredEnvironment("ELECTROBUN_UPDATER_E2E_NAME");
const identifier = requiredEnvironment("ELECTROBUN_UPDATER_E2E_IDENTIFIER");
const baseUrl = requiredEnvironment("ELECTROBUN_UPDATER_E2E_BASE_URL");
const managedAppId = process.env.ELECTROBUN_UPDATER_E2E_MANAGED_APP_ID;
const managedApiUrl = process.env.ELECTROBUN_UPDATER_E2E_MANAGED_API_URL;
const insightsEnabled = process.env.ELECTROBUN_UPDATER_E2E_INSIGHTS === "1";
const witness = process.env.ELECTROBUN_UPDATER_E2E_WITNESS;
if (Boolean(managedAppId) !== Boolean(managedApiUrl) || (insightsEnabled && !managedAppId)) {
	throw new Error("Managed lifecycle requires both an app ID and an explicit test API URL");
}

if (!["1.0.0", "2.0.0", "3.0.0", "4.0.0"].includes(version)) {
	throw new Error(`unsupported updater lifecycle fixture version: ${version}`);
}

export default {
	...(macosExpanded ? { scripts: { postWrap: "src/post-wrap.ts" } } : {}),
	app: {
		name: appName,
		identifier,
		version,
		description: "Updater lifecycle test fixture",
	},
	runtime: {
		exitOnLastWindowClosed: false,
	},
	build: {
		mainProcess,
		...(witness ? { sidecars: { witness: { root: "src", binary: witness } } } : {}),
		buildFolder: "build",
		artifactFolder: "artifacts",
		bun: {
			entrypoint: "src/bun/index.ts",
		},
		cottontail: {
			entrypoint: "src/bun/index.ts",
		},
		copy: {
			"src/release-marker.txt": "updater-lifecycle-release-marker.txt",
		},
		mac: {
			bundleCEF: false,
			bundleWGPU: false,
			codesign: macosExpanded,
			...(macosExpanded ? { bundleMode: "expanded" } : {}),
			notarize: false,
			createDmg: true,
		},
		linux: {
			bundleCEF: false,
			bundleWGPU: false,
		},
		win: {
			bundleCEF: false,
			bundleWGPU: false,
			codesign: Boolean(process.env.ELECTROBUN_UPDATER_E2E_SIGNING_THUMBPRINT),
			...(process.env.ELECTROBUN_UPDATER_E2E_SIGNING_THUMBPRINT ? {
				icon: process.env.ELECTROBUN_UPDATER_E2E_SIGNING_ICON === "1" ? "src/signing-icon.png" : undefined,
				signing: {
					provider: "certificateStore",
					certificateThumbprint: process.env.ELECTROBUN_UPDATER_E2E_SIGNING_THUMBPRINT,
					timestampServer: false,
				},
			} : {}),
		},
	},
	release: {
		...(managedAppId ? { managed: { appId: managedAppId, apiUrl: managedApiUrl } } : { baseUrl }),
		generatePatch: true,
		...(process.env.ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS === "1" ? {
			headlessInstaller: { enabled: true, defaults: { signingFixture: { version } } },
		} : {}),
	},
	...(insightsEnabled ? { insights: { appId: managedAppId, apiUrl: managedApiUrl, enabled: true } } : {}),
};
