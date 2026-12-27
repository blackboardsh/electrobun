import type { ElectrobunConfig } from "./ElectrobunConfig";
import type { SupportedOS, SupportedArch } from "../shared/platform";
import { assertValidVersionPins } from "./validate";

type Build = NonNullable<ElectrobunConfig["build"]>;
type Source = NonNullable<Build["mainProcess"]>;
export type SidecarTarget = `${SupportedOS}-${SupportedArch}`;
type Launch = {
	/** Permit arguments following the fixed entrypoint. Never a shell command. */
	allowArgs: boolean;
	/** Only these environment names may be supplied by the caller. */
	env: string[];
};

type Options = {
	[K in Source]: K extends "spark" | "hop"
		? Omit<NonNullable<Build[K]>, "view" | "optimize"> & (K extends "spark" ? { optimize?: "releaseSmall" } : {})
		: NonNullable<Build[K]>;
};
type SourceConfig = {
	[K in Source]: { mainProcess: K; binary?: never }
		& Pick<Partial<Options>, K>
		& Partial<Record<Exclude<Source, K>, never>>;
}[Source];
type BinaryConfig = {
	binary: string | Partial<Record<SidecarTarget, string>>;
	mainProcess?: never;
} & Partial<Record<Source, never>>;

export type SidecarConfig = {
	/** Project-relative directory. Source and file paths are relative to this root. */
	root?: string;
	/** Companion files to stage with their relative paths intact. */
	files?: string[];
	launch?: Partial<Launch>;
} & (SourceConfig | BinaryConfig);

/** Opt-in adapter contract. Do not expose on ElectrobunConfig until Hutch consumes it. */
export type SidecarBuildConfig = Build & { sidecars?: Record<string, SidecarConfig> };

type StagedSidecar = { executable: string; launch: Launch } & (
	| { runtime: "binary" | "zig" | "rust" | "go" | "odin"; entrypoint?: never }
	| { runtime: "bun" | "cottontail" | "spark"; entrypoint: string }
);

/** Paths are relative to the directory containing sidecars.json. */
export type SidecarManifest = {
	schemaVersion: 1;
	target: SidecarTarget;
	sidecars: Record<string, StagedSidecar>;
};

type RecordValue = Record<string, unknown>;
function record(value: unknown, label: string, keys?: readonly string[]): RecordValue {
	if (!value || typeof value !== "object" || Array.isArray(value) ||
		![Object.prototype, null].includes(Object.getPrototypeOf(value))) {
		throw new Error(`${label} must be an object`);
	}
	if (keys) {
		for (const key of Object.keys(value)) {
			if (!keys.includes(key)) throw new Error(`Unexpected ${label}.${key}`);
		}
	}
	return value as RecordValue;
}

function checkTarget(target: unknown): asserts target is SidecarTarget {
	if (typeof target !== "string" || !/^(macos|win|linux)-(arm64|x64)$/.test(target)) {
		throw new Error(`Invalid sidecar target: ${target}`);
	}
}

const reserved = /^(con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])(?:\.|$)/i;
function entries(value: unknown, label: string): [string, unknown][] {
	const items = Object.entries(record(value, label));
	const names = new Set<string>();
	for (const [name] of items) {
		if (!/^[A-Za-z0-9][A-Za-z0-9_-]*$/.test(name) || reserved.test(name) ||
			names.has(name.toLowerCase())) {
			throw new Error(`Invalid or duplicate ${label} name: ${name}`);
		}
		names.add(name.toLowerCase());
	}
	return items;
}

function path(value: unknown, label: string): string {
	if (typeof value !== "string" || value.split("/").some(part =>
		!part || /[. ]$|[<>:"\\|?*\x00-\x1F]/.test(part) || reserved.test(part))) {
		throw new Error(`${label} must be a portable relative path`);
	}
	return value;
}

function projectPath(value: unknown, label: string): string {
	return path(typeof value === "string" ? value.replace(/^\.\//, "") : value, label);
}

function strings(value: unknown, label: string): string[] {
	if (!Array.isArray(value) || Array.from(value).some(s => typeof s !== "string" || !s)) {
		throw new Error(`${label} must be an array of nonempty strings`);
	}
	return value;
}

function unique(items: string[], label: string) {
	if (new Set(items.map(s => s.toLowerCase())).size !== items.length) {
		throw new Error(`Duplicate ${label}`);
	}
}

function launch(value: unknown, label: string, staged: boolean): Launch {
	const options = record(value, label, ["allowArgs", "env"]);
	const { allowArgs = staged ? undefined : false, env = staged ? undefined : [] } = options;
	if (typeof allowArgs !== "boolean") throw new Error(`${label}.allowArgs must be boolean`);
	const names = strings(env, `${label}.env`);
	unique(names, `${label}.env`);
	if (names.some(name => !/^[A-Za-z_][A-Za-z0-9_]*$/.test(name))) {
		throw new Error(`Invalid environment name in ${label}.env`);
	}
	return { allowArgs, env: names };
}

const bundleKeys = ["entrypoint", "external", "define", "alias", "minify", "sourcemap", "target"];
const optionKeys = {
	bun: bundleKeys,
	cottontail: [...bundleKeys, "capabilities", "bytecode"],
	spark: ["entrypoint", "optimize"],
	hop: ["entrypoint"],
	zig: ["version"],
	rust: ["version", "manifest", "binary"],
	go: ["version", "package"],
	odin: ["version", "entrypoint"],
} satisfies Record<Source, string[]>;

function sourceOptions(runtime: Source, value: unknown, label: string) {
	const options = record(value, label, optionKeys[runtime]);
	assertValidVersionPins({ build: { [runtime]: options } });
	for (const [key, v] of Object.entries(options)) {
		const field = `${label}.${key}`;
		switch (key) {
			case "version": break;
			case "entrypoint":
			case "manifest": projectPath(v, field); break;
			case "binary":
				if (/^-|\//.test(path(v, field))) {
					throw new Error(`${field} must name a Cargo binary`);
				}
				break;
			case "package":
				if (v !== "." && projectPath(v, field).startsWith("-")) throw new Error(`Invalid ${field}`);
				break;
			case "external":
			case "capabilities": strings(v, field); break;
			case "alias":
			case "define":
				if (Object.values(record(v, field)).some(s => typeof s !== "string")) {
					throw new Error(`${field} values must be strings`);
				}
				break;
			case "target":
				if (typeof v !== "string" || !v) strings(v, field);
				break;
			case "minify":
				if (typeof v !== "boolean") throw new Error(`Invalid ${field}`);
				break;
			case "bytecode":
				if (typeof v !== "boolean" && v !== "obfuscate") throw new Error(`Invalid ${field}`);
				break;
			case "sourcemap":
				if (typeof v === "boolean" || v === "inline" || v === "linked" || v === "external") break;
				throw new Error(`Invalid ${field}`);
			case "optimize":
				if (v === "releaseSmall") break;
				throw new Error(`Invalid ${field}`);
		}
	}
	return options;
}

export type SidecarPlan = {
	root: string;
	files: string[];
	launch: Launch;
} & ({ runtime: "binary"; binary: string } | {
	[K in Exclude<Source, "hop">]: { runtime: K; options: Options[K] };
}[Exclude<Source, "hop">]);

/**
 * Resolve declarations before invoking any compiler. The staging adapter must
 * also check real paths, regular files, executable permissions and architecture.
 */
export function planSidecars(
	value: unknown,
	target: SidecarTarget,
	multiTarget = false,
): Record<string, SidecarPlan> {
	checkTarget(target);
	const plans: Record<string, SidecarPlan> = Object.create(null);
	if (value === undefined) return plans;
	for (const [name, raw] of entries(value, "build.sidecars")) {
		const label = `build.sidecars.${name}`;
		const config = record(raw, label);
		const { root = ".", files = [], launch: policy = {}, mainProcess } = config;
		const common = {
			root: root === "." ? "." : projectPath(root, `${label}.root`),
			files: strings(files, `${label}.files`).map(file => projectPath(file, `${label}.files`)),
			launch: launch(policy, `${label}.launch`, false),
		};
		const keys = ["root", "files", "launch"];
		if (Object.hasOwn(config, "binary")) {
			record(config, label, [...keys, "binary"]);
			let binary = config["binary"];
			if (typeof binary === "string") {
				if (multiTarget) throw new Error(`${label}.binary requires a target map`);
			} else {
				const map = record(binary, `${label}.binary`);
				for (const [key, file] of Object.entries(map)) {
					checkTarget(key);
					projectPath(file, `${label}.binary.${key}`);
				}
				if (!Object.hasOwn(map, target)) throw new Error(`Missing ${label}.binary.${target}`);
				binary = map[target];
			}
			const selected = projectPath(binary, `${label}.binary`);
			if (target.startsWith("win-") && !selected.toLowerCase().endsWith(".exe")) {
				throw new Error(`${label}.binary must end in .exe on Windows`);
			}
			unique([...common.files, selected], `${label} file`);
			plans[name] = { ...common, runtime: "binary", binary: selected };
		} else {
			if (typeof mainProcess !== "string" || !Object.hasOwn(optionKeys, mainProcess)) {
				throw new Error(`${label} requires a supported mainProcess or binary`);
			}
			record(config, label, [...keys, "mainProcess", mainProcess]);
			const { [mainProcess]: options = {} } = config;
			unique(common.files, `${label} file`);
			plans[name] = {
				...common,
				runtime: mainProcess === "hop" ? "spark" : mainProcess,
				options: sourceOptions(mainProcess as Source, options, `${label}.${mainProcess}`),
			} as SidecarPlan;
		}
	}
	return plans;
}

export function validateSidecarManifest(value: unknown, target: SidecarTarget): SidecarManifest {
	checkTarget(target);
	const { schemaVersion, target: actual, sidecars } = record(value, "manifest", ["schemaVersion", "target", "sidecars"]);
	if (schemaVersion !== 1 || actual !== target) throw new Error("Unsupported sidecar manifest version or target");
	for (const [name, raw] of entries(sidecars, "sidecars")) {
		const label = `sidecars.${name}`;
		const entry = record(raw, label, ["runtime", "executable", "entrypoint", "launch"]);
		const { runtime, executable, entrypoint } = entry;
		if (typeof runtime !== "string" || runtime === "hop" ||
			(runtime !== "binary" && !Object.hasOwn(optionKeys, runtime))) {
			throw new Error(`Unsupported ${label}.runtime`);
		}
		const guest = ["bun", "cottontail", "spark"].includes(runtime);
		const file = path(executable, `${label}.executable`);
		if (target.startsWith("win-") && !file.toLowerCase().endsWith(".exe")) {
			throw new Error(`${label}.executable must end in .exe on Windows`);
		}
		if (!file.startsWith(guest ? "_runtimes/" : `${name}/`)) {
			throw new Error(`Invalid ${label}.executable location`);
		}
		if (guest ? !path(entrypoint, `${label}.entrypoint`).startsWith(`${name}/`) : Object.hasOwn(entry, "entrypoint")) {
			throw new Error(`Invalid ${label}.entrypoint`);
		}
		launch(entry["launch"], `${label}.launch`, true);
	}
	return value as SidecarManifest;
}

/** An adapter returns staged paths only. The plan owns runtime and permissions. */
export type SidecarArtifact = { executable: string; entrypoint?: string };

/** Omit sidecars.json entirely when the app declares no helpers. */
export function createSidecarManifest(
	target: SidecarTarget,
	plans: Record<string, SidecarPlan>,
	artifacts: Record<string, SidecarArtifact>,
): SidecarManifest | undefined {
	const sidecars: Record<string, unknown> = Object.create(null);
	for (const [name, artifact] of Object.entries(artifacts)) {
		if (!Object.hasOwn(plans, name)) throw new Error(`Undeclared sidecar artifact: ${name}`);
		record(artifact, name, ["executable", "entrypoint"]);
	}
	for (const [name, { runtime, launch }] of Object.entries(plans)) {
		if (!Object.hasOwn(artifacts, name)) throw new Error(`Missing sidecar artifact: ${name}`);
		sidecars[name] = { ...artifacts[name], runtime, launch };
	}
	if (!Object.keys(sidecars).length) return undefined;
	return validateSidecarManifest({ schemaVersion: 1, target, sidecars }, target);
}
