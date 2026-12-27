import {
	isExactOdinRelease,
	isStrictSemVer,
} from "../shared/strict-semver.js";

const LEGACY_BUN_VERSION_CONFIG_ERROR =
	"Per-project Bun runtime version selection is not supported. Electrobun ships one pinned Bun runtime version.";

function record(value: unknown): Record<string, unknown> | undefined {
	return value !== null && typeof value === "object" && !Array.isArray(value)
		? (value as Record<string, unknown>)
		: undefined;
}

function assertExactVersion(
	value: unknown,
	label: string,
	isValid: (value: unknown) => boolean,
): void {
	if (!isValid(value)) {
		throw new Error(
			`${label} must be an exact version, got ${JSON.stringify(value)}. Versions must use strict SemVer 2.0.0${isValid === isExactOdinRelease ? " or an Odin dev-YYYY-MM[a-z] release" : ""}; ranges, channels, paths, and aliases are not supported.`,
		);
	}
}

export function assertNoLegacyBunVersionConfig(config: unknown): void {
	const configRecord = record(config);
	if (!configRecord) return;

	const build = record(configRecord["build"]);
	if (!build) return;

	if (
		Object.hasOwn(build, "bunVersion") ||
		Object.hasOwn(build, "bunnyBun")
	) {
		throw new Error(LEGACY_BUN_VERSION_CONFIG_ERROR);
	}
}

/** Validate application-owned native toolchain overrides. */
export function assertValidVersionPins(config: unknown): void {
	const configRecord = record(config);
	if (!configRecord) {
		throw new Error("electrobun.config.ts must export a configuration object.");
	}
	if (Object.hasOwn(configRecord, "electrobun")) {
		throw new Error(
			"electrobun.config.ts does not select the Electrobun product version. Move electrobun.version to hutch.config.ts.",
		);
	}

	const build = record(configRecord["build"]);
	if (!build) return;

	assertNativeVersionPins(build, "build");
	const sidecars = record(build["sidecars"]);
	if (!sidecars) return;
	for (const [name, value] of Object.entries(sidecars)) {
		const helper = record(value);
		if (helper) assertNativeVersionPins(helper, `build.sidecars.${name}`);
	}
}

function assertNativeVersionPins(build: Record<string, unknown>, path: string): void {
	for (const language of ["zig", "rust", "go", "odin"] as const) {
		const languageConfig = record(build[language]);
		if (!languageConfig || !Object.hasOwn(languageConfig, "version")) continue;
		assertExactVersion(
			languageConfig["version"],
			`${path}.${language}.version`,
			language === "odin" ? isExactOdinRelease : isStrictSemVer,
		);
	}
}
