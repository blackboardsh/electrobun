import { describe, expect, test } from "bun:test";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { ZIG_VERSION } from "../package/src/shared/build-dependencies";
import { desktopTemplateIds, mobileOnlyTemplateIds } from "./desktop-catalog.mjs";
import { checkStudioStyles, studioStyles } from "./studio-styles.mjs";

type TemplateManifest = {
	dependencies?: Record<string, string>;
	devDependencies?: Record<string, string>;
	optionalDependencies?: Record<string, string>;
	scripts?: unknown;
};

type HutchLock = {
	lockfileVersion?: number;
	workspaces?: Record<
		string,
		{
			dependencies?: Record<string, string>;
			devDependencies?: Record<string, string>;
			optionalDependencies?: Record<string, string>;
		}
	>;
};

type BuiltInPackageManager = "hutch" | "npm" | "bun" | "pnpm" | "yarn";

const packageManagerLockfiles: Record<
	BuiltInPackageManager,
	readonly string[]
> = {
	hutch: ["hutch.lock"],
	npm: ["package-lock.json"],
	bun: ["bun.lock", "bun.lockb"],
	pnpm: ["pnpm-lock.yaml"],
	yarn: ["yarn.lock"],
};
const knownPackageManagerLockfiles = [
	...new Set(Object.values(packageManagerLockfiles).flat()),
];

const templatesRoot = import.meta.dirname;
const electrobunProductConfigPattern =
	/(?:^|[{,]\s*)(?:electrobun|["']electrobun["'])\s*:/s;
const odinWgpuTemplates = [
	"odin-alchemy-wgpu",
	"odin-fluid-wgpu",
	"odin-jelly-bunny-wgpu",
	"odin-particles-wgpu",
	"odin-tree-wgpu",
] as const;
const expectedPackageFreeTemplates = [
	"all",
	"go-maze-wgpu",
	...odinWgpuTemplates,
	"rust-bvh",
	"rust-flock-wgpu",
	"zig-ui",
	"zig-wgpu",
] as const;
const templateNames = desktopTemplateIds(templatesRoot);

function readManifest(templateName: string): TemplateManifest | undefined {
	const path = join(templatesRoot, templateName, "package.json");
	if (!existsSync(path)) return undefined;
	return JSON.parse(
		readFileSync(path, "utf8"),
	) as TemplateManifest;
}

function pragmaPins(source: string): string {
	return source.match(/^\/\/\s*@hutch\s+([^\r\n]+)$/m)?.[1] ?? "";
}

function configuredPackageManager(source: string): string | undefined {
	const selection = source.match(
		/\bpackageManager\s*:\s*(?:["']([^"']+)["']|\{[\s\S]*?\bname\s*:\s*["']([^"']+)["'])/,
	);
	return selection?.[1] ?? selection?.[2];
}

function isBuiltInPackageManager(
	name: string,
): name is BuiltInPackageManager {
	return Object.hasOwn(packageManagerLockfiles, name);
}

function lockfileSelectionIssues(
	manager: BuiltInPackageManager,
	existingLockfiles: readonly string[],
): string[] {
	const ownedLockfiles = packageManagerLockfiles[manager];
	const selectedLockfiles = existingLockfiles.filter((lockfile) =>
		ownedLockfiles.includes(lockfile),
	);
	const issues = existingLockfiles
		.filter((lockfile) => !ownedLockfiles.includes(lockfile))
		.map((lockfile) => `${lockfile} belongs to a different package manager`);

	if (selectedLockfiles.length === 0) {
		issues.push(`missing ${ownedLockfiles.join(" or ")}`);
	} else if (selectedLockfiles.length > 1) {
		issues.push(`contains multiple ${manager} lockfiles`);
	}
	return issues;
}

function collectTemplateTextFiles(directory: string): string[] {
	const files: string[] = [];
	for (const entry of readdirSync(directory, { withFileTypes: true })) {
		if (
			[".hutch", "build", "dist", "node_modules", "vendors"].includes(
				entry.name,
			)
		) {
			continue;
		}
		const path = join(directory, entry.name);
		if (entry.isDirectory()) {
			files.push(...collectTemplateTextFiles(path));
		} else if (/\.(?:[cm]?[jt]sx?|md|txt)$/.test(entry.name)) {
			files.push(path);
		}
	}
	return files;
}

describe("Spark Component Studio styles", () => {
	test("the standalone starter contains the current GPU UI components", () => {
		checkStudioStyles();
	});

	test("refreshing the shared prefix preserves the Studio section and is idempotent", () => {
		const studio = "/* Studio */\n.studio { padding: 1px; }\n";
		for (const eol of ["\n", "\r\n"]) {
			const shared = ".eb-spinner { animation: none; }" + eol;
			const current = studioStyles("old rule\n", studio);
			const updated = studioStyles(shared, current);
			expect(updated).toBe(shared + eol + studio);
			expect(studioStyles(shared, updated)).toBe(updated);
			expect(studioStyles(shared.trimEnd(), updated)).toBe(shared.trimEnd() + "\n\n" + studio);
		}
	});

	test("an ambiguous template cannot overwrite Studio rules", () => {
		for (const input of ["no section", "prefix /* Studio */", "/* Studio */\n/* Studio */"]) {
			expect(() => studioStyles("updated", input)).toThrow("Expected one");
		}
	});
});

describe("Electrobun template package boundaries", () => {
	// Keep the normal per-test deadline even on cold, IO-constrained VMs.
	// The catalog contract remains independent of the individual file checks.
	const hopWithPackages = new Set([
		"spark-angular", "spark-react-tailwind-vite", "spark-solid", "spark-sqlite-crud",
		"spark-svelte", "spark-tailwind-vanilla", "spark-vanilla-vite", "spark-vue",
	]);
	const hopNames = templateNames.filter(name => !name.startsWith("spark-") && name !== "rust-bvh")
		.map(name => "spark-" + name).concat(
			"spark-bvh", "spark-clouds", "spark-ui-kitchen-sink",
			"spark-drift-belt", "spark-rally-club", "spark-prism-break",
			"spark-moonfall", "spark-cursor-bunny", "spark-light-garden",
		).sort();
	const packageFree = new Set([
		...expectedPackageFreeTemplates,
		...hopNames.filter(name => !hopWithPackages.has(name)),
	]);
	test("catalog includes all Spark and package-free templates", () => {
		expect(templateNames.filter(name => name.startsWith("spark-"))).toEqual(hopNames);
		expect(templateNames.filter(name => packageFree.has(name))).toEqual([...packageFree].sort());
	});

	test.each(hopNames)("%s provides the Spark entrypoint and assets", name => {
		const config = readFileSync(join(templatesRoot, name, "electrobun.config.ts"), "utf8");
		expect(config).toContain('mainProcess: "spark"');
		for (const file of ["main.ts", "view.html", "style.css", "icon.png", "icon.ico"])
			expect(existsSync(join(templatesRoot, name, file))).toBe(true);
	});

	function manifestIssues(templateName: string): string[] {
		const invalidManifests: string[] = [];
		const templateRoot = join(templatesRoot, templateName);
		const manifest = readManifest(templateName);
		expect(manifest === undefined).toBe(packageFree.has(templateName));
		const hutchPath = join(templateRoot, "hutch.config.ts");
		const hutch = existsSync(hutchPath) ? readFileSync(hutchPath, "utf8") : "";
		const selectedManager = configuredPackageManager(hutch);
		const existingLockfiles = knownPackageManagerLockfiles.filter((lockfile) =>
			existsSync(join(templateRoot, lockfile)),
		);
		if (!manifest) {
			if (selectedManager !== undefined) {
				invalidManifests.push(
					`${templateName}: package-free template selects ${selectedManager}`,
				);
			}
			for (const lockfile of existingLockfiles) {
				invalidManifests.push(
					`${templateName}: package-free template contains ${lockfile}`,
				);
			}
			return invalidManifests;
		}
		// Hutch's built-in resolver is the default; templates only declare
		// a packageManager to opt out of it.
		const effectiveManager = selectedManager ?? "hutch";
		if (!isBuiltInPackageManager(effectiveManager)) {
			invalidManifests.push(
				`${templateName}: release template uses unsupported package manager ${effectiveManager}`,
			);
			return invalidManifests;
		}
		const hasAnyDependencies = (
			["dependencies", "devDependencies", "optionalDependencies"] as const
		).some((field) => Object.keys(manifest[field] ?? {}).length > 0);
		if (hasAnyDependencies) {
			for (const issue of lockfileSelectionIssues(
				effectiveManager,
				existingLockfiles,
			)) {
				invalidManifests.push(`${templateName}: ${issue}`);
			}
		} else {
			for (const lockfile of existingLockfiles) {
				invalidManifests.push(
					`${templateName}: dependency-free template contains ${lockfile}`,
				);
			}
		}
		if (manifest.scripts !== undefined) {
			invalidManifests.push(`${templateName}: package.json contains scripts`);
		}
		for (const field of [
			"dependencies",
			"devDependencies",
			"optionalDependencies",
		] as const) {
			if (manifest[field]?.electrobun !== undefined) {
				invalidManifests.push(
					`${templateName}: package.json ${field} contains electrobun`,
				);
			}
		}

		if (effectiveManager !== "hutch") {
			return invalidManifests;
		}
		const lockPath = join(templateRoot, "hutch.lock");
		if (!existsSync(lockPath)) return invalidManifests;
		// hutch.lock allows trailing commas; strip them before parsing.
		const lock = JSON.parse(
			readFileSync(lockPath, "utf8").replace(/,(\s*[}\]])/g, "$1"),
		) as HutchLock;
		if (lock.lockfileVersion !== 1) {
			invalidManifests.push(
				`${templateName}: expected hutch.lock v1, received ${lock.lockfileVersion}`,
			);
		}
		const lockRoot = lock.workspaces?.[""];
		for (const field of [
			"dependencies",
			"devDependencies",
			"optionalDependencies",
		] as const) {
			if (JSON.stringify(lockRoot?.[field] ?? {}) !== JSON.stringify(manifest[field] ?? {})) {
				invalidManifests.push(
					`${templateName}: hutch.lock ${field} does not match package.json`,
				);
			}
		}
		return invalidManifests;
	}

	test.each(templateNames)("%s manifests and selected lockfiles contain only application dependencies", name => {
		expect(manifestIssues(name)).toEqual([]);
	});

	test("Bun is a first-class package-manager and lockfile selection", () => {
		expect(
			configuredPackageManager('export default { packageManager: "bun" };'),
		).toBe("bun");
		expect(lockfileSelectionIssues("bun", ["bun.lock"])).toEqual([]);
		expect(lockfileSelectionIssues("bun", ["bun.lockb"])).toEqual([]);
		expect(lockfileSelectionIssues("bun", ["package-lock.json"])).toEqual([
			"package-lock.json belongs to a different package manager",
			"missing bun.lock or bun.lockb",
		]);
	});

	function configIssues(templateName: string): string[] {
		const invalidConfigs: string[] = [];
		const templateRoot = join(templatesRoot, templateName);
		const hasManifest = existsSync(join(templateRoot, "package.json"));
		const hutchPath = join(templateRoot, "hutch.config.ts");
		const electrobunPath = join(templateRoot, "electrobun.config.ts");
		const tsconfigPath = join(templateRoot, "tsconfig.json");
		const gitignorePath = join(templateRoot, ".gitignore");
		if (!existsSync(hutchPath)) {
			invalidConfigs.push(`${templateName}: missing hutch.config.ts`);
			return invalidConfigs;
		}
		const hutch = readFileSync(hutchPath, "utf8");
		// Repository templates are local-development inputs. Publication
		// stamps the exact product version into the staged archive copy.
		if (pragmaPins(hutch) !== "") {
			invalidConfigs.push(`${templateName}: templates must not carry a // @hutch pragma`);
		}
		const selectedManager = configuredPackageManager(hutch);
		const hasInstallTask = /\binstall\s*:/.test(hutch);
		const hasFrozenInstall =
			/\binstall\s*:\s*\["hutch", "install", "--frozen-lockfile"\]/.test(
				hutch,
			);
		const hardcodedPackageManagerCommand =
			/\[\s*["'](?:npm|bun|pnpm|yarn)["']\s*,/.test(hutch) ||
			/:\s*["'](?:npm|bun|pnpm|yarn)\s+(?:ci|install|exec|x|run)\b/.test(
				hutch,
			);
		if (hasManifest) {
			// Templates use Hutch's built-in resolver; selecting an external
			// package manager is a deliberate opt-out, not the default.
			if (selectedManager !== undefined) {
				invalidConfigs.push(
					`${templateName}: template selects ${selectedManager} instead of the built-in resolver`,
				);
			}
			if (!hasFrozenInstall) {
				invalidConfigs.push(
					`${templateName}: install is not a frozen hutch install`,
				);
			}
			if (hardcodedPackageManagerCommand) {
				invalidConfigs.push(
					`${templateName}: task hardcodes a package-manager executable`,
				);
			}
		} else {
			if (selectedManager !== undefined) {
				invalidConfigs.push(
					`${templateName}: package-free template selects ${selectedManager}`,
				);
			}
			if (hasInstallTask) {
				invalidConfigs.push(
					`${templateName}: package-free template contains an install task`,
				);
			}
		}

		const electrobun = readFileSync(electrobunPath, "utf8");
		if (electrobunProductConfigPattern.test(hutch)) {
			invalidConfigs.push(
				`${templateName}: repository template sources must not pin electrobun.version; publication stamps the staged copy`,
			);
		}
		if (electrobunProductConfigPattern.test(electrobun)) {
			invalidConfigs.push(
				`${templateName}: electrobun.config.ts contains product selection`,
			);
		}

		if (!existsSync(tsconfigPath)) {
			invalidConfigs.push(`${templateName}: missing tsconfig.json`);
		} else {
			const tsconfig = JSON.parse(readFileSync(tsconfigPath, "utf8")) as {
				extends?: string;
			};
			if (tsconfig.extends !== "./.hutch/devkit/tsconfig.json") {
				invalidConfigs.push(`${templateName}: tsconfig does not extend the devkit`);
			}
		}

		if (
			!existsSync(gitignorePath) ||
			!readFileSync(gitignorePath, "utf8").split(/\r?\n/).includes(".hutch/")
		) {
			invalidConfigs.push(`${templateName}: .hutch is not ignored`);
		}
		return invalidConfigs;
	}

	test.each(templateNames)("Hutch owns %s tasks and release metadata", name => {
		expect(configIssues(name)).toEqual([]);
	});

	test("every template exposes a stable build through hutch run build", () => {
		const invalidScripts: string[] = [];

		for (const templateName of templateNames) {
			const manifest = readManifest(templateName) ?? {};
			const hutch = readFileSync(
				join(templatesRoot, templateName, "hutch.config.ts"),
				"utf8",
			);
			const usesVite = Boolean(
				manifest.dependencies?.vite ?? manifest.devDependencies?.vite,
			);
			const expected = usesVite
				? 'build: "hutch electrobun prepare && hutch pm exec -- vite build && hutch electrobun build --env=stable"'
				: 'build: ["hutch", "electrobun", "build", "--env=stable"]';

			if (!hutch.includes(expected)) {
				invalidScripts.push(
					`${templateName}: hutch.config.ts is missing ${JSON.stringify(expected)}`,
				);
			}
		}

		expect(invalidScripts).toEqual([]);
	});

	test("every Vite template resolves Electrobun from the projected devkit", () => {
		const invalidConfigs: string[] = [];
		for (const templateName of templateNames) {
			const manifest = readManifest(templateName);
			if (manifest?.devDependencies?.vite === undefined) continue;
			const configPath = join(templatesRoot, templateName, "vite.config.ts");
			if (!existsSync(configPath)) {
				invalidConfigs.push(`${templateName}: missing vite.config.ts`);
				continue;
			}
			const config = readFileSync(configPath, "utf8");
			if (
				!config.includes(
					'from "./.hutch/devkit/api/config/electrobun-vite"',
				) ||
				!config.includes("alias: electrobunViteAliases(")
			) {
				invalidConfigs.push(
					`${templateName}: Vite does not use the projected Electrobun SDK`,
				);
			}

			const hutch = readFileSync(
				join(templatesRoot, templateName, "hutch.config.ts"),
				"utf8",
			);
			for (const task of ["start", "dev", "hmr", "build", '"build:canary"']) {
				if (!hutch.includes(`${task}: "hutch electrobun prepare && hutch pm exec -- vite`)) {
					invalidConfigs.push(
						`${templateName}: ${task} loads Vite before preparing the devkit`,
					);
				}
			}
		}

		expect(invalidConfigs).toEqual([]);
	});

	test("the Rust template owns its Cargo build and release profiles", () => {
		const cargo = readFileSync(
			join(templatesRoot, "rust-flock-wgpu", "Cargo.toml"),
			"utf8",
		).replaceAll("\r\n", "\n");
		const config = readFileSync(
			join(templatesRoot, "rust-flock-wgpu", "electrobun.config.ts"),
			"utf8",
		);

		expect(cargo).toContain('[dependencies]\nelectrobun = { path = ".hutch/devkit/rust-sdk" }');
		expect(cargo).toContain("[profile.dev]\nopt-level = 2\ndebug = 0");
		expect(cargo).toContain('[profile.release]\nopt-level = "z"\nstrip = "symbols"');
		expect(config).toContain('manifest: "Cargo.toml"');
		expect(config).toContain('binary: "main"');
		const rustConfig = config.match(/\brust:\s*\{[\s\S]*?\n\t\t\},/)?.[0];
		expect(rustConfig).toBeDefined();
		expect(rustConfig).not.toContain("entrypoint:");
	});

	test("template READMEs do not bypass the stable build script", () => {
		const invalidDocs: string[] = [];

		for (const templateName of templateNames) {
			const readmePath = join(templatesRoot, templateName, "README.md");
			if (!existsSync(readmePath)) continue;

			const readme = readFileSync(readmePath, "utf8");
			if (/\b(?:npm|bun|pnpm|yarn)\s+run\s+build\b/.test(readme)) {
				invalidDocs.push(`${templateName}: bypasses hutch run build`);
			}
			if (/\b(?:npm|bun|pnpm|yarn)\s+(?:ci|install|start)\b/.test(readme)) {
				invalidDocs.push(
					`${templateName}: bypasses the Hutch package-manager boundary`,
				);
			}
			if (readme.includes("hutch install")) {
				invalidDocs.push(`${templateName}: bypasses the explicit install script`);
			}
			if (readme.includes("installs dependencies on the first run")) {
				invalidDocs.push(`${templateName}: promises implicit dependency installation`);
			}
			if (readme.includes("hutch electrobun build --env=production")) {
				invalidDocs.push(`${templateName}: uses the retired production alias`);
			}
		}

		expect(invalidDocs).toEqual([]);
	});

	test("TypeScript templates use the runtime-neutral main SDK namespace", () => {
		const legacyImports: string[] = [];

		for (const templateName of templateNames) {
			const templateRoot = join(templatesRoot, templateName);
			for (const file of collectTemplateTextFiles(templateRoot)) {
				if (readFileSync(file, "utf8").includes("electrobun/bun")) {
					legacyImports.push(file.slice(templatesRoot.length + 1));
				}
			}
		}

		expect(legacyImports).toEqual([]);
	});

	test("graphics showcases own their third-party JavaScript libraries", () => {
		const babylonManifest = readManifest("wgpu-babylon");
		const threeManifest = readManifest("wgpu-threejs");
		const babylonSource = readFileSync(
			join(templatesRoot, "wgpu-babylon", "src", "bun", "index.ts"),
			"utf8",
		);
		const threeSource = readFileSync(
			join(templatesRoot, "wgpu-threejs", "src", "bun", "index.ts"),
			"utf8",
		);

		expect(babylonManifest?.dependencies?.["@babylonjs/core"]).toBe(
			"^7.45.0",
		);
		expect(babylonSource).toContain(
			'import * as babylon from "@babylonjs/core";',
		);
		expect(threeManifest?.dependencies?.three).toBe("^0.165.0");
		expect(threeManifest?.devDependencies?.["@types/three"]).toBe(
			"^0.165.0",
		);
		expect(threeSource).toContain('import * as three from "three";');
	});

	test("Zig templates pin the devkit compiler", () => {
		for (const name of ["zig-ui", "zig-wgpu"]) {
			const config = readFileSync(join(templatesRoot, name, "electrobun.config.ts"), "utf8");
			expect(config.match(/\bzig:\s*\{[\s\S]*?version:\s*"([^"]+)"/)?.[1]).toBe(ZIG_VERSION);
		}
	});

	test("Zig WGPU owns its Zig 0.17 build graph", () => {
		const templateRoot = join(templatesRoot, "zig-wgpu");
		const buildPath = join(templateRoot, "build.zig");
		expect(existsSync(buildPath)).toBe(true);
		const build = readFileSync(buildPath, "utf8");
		for (const contract of [
			'"electrobun-sdk"',
			"standardTargetOptions",
			"standardOptimizeOption",
			'.name = "main"',
			"installArtifact",
		]) {
			expect(build).toContain(contract);
		}

		const config = readFileSync(
			join(templateRoot, "electrobun.config.ts"),
			"utf8",
		);
		expect(config).not.toContain('entrypoint: "src/zig/main.zig"');
	});

	test("Odin WGPU showcases keep the native cross-platform template contract", () => {
		const invalidTemplates: string[] = [];

		for (const templateName of odinWgpuTemplates) {
			const templateRoot = join(templatesRoot, templateName);
			const configPath = join(templateRoot, "electrobun.config.ts");
			const requiredFiles = [
				"README.md",
				"hutch.config.ts",
				"src/mainview/index.css",
				"src/mainview/index.html",
				"src/mainview/index.ts",
				"src/odin/main.odin",
				"tsconfig.json",
			];

			for (const file of requiredFiles) {
				if (!existsSync(join(templateRoot, file))) {
					invalidTemplates.push(`${templateName}: missing ${file}`);
				}
			}
			if (!existsSync(configPath)) continue;

			const config = readFileSync(configPath, "utf8");
			if (!/mainProcess:\s*["']odin["']/.test(config)) {
				invalidTemplates.push(`${templateName}: mainProcess is not odin`);
			}
			if ((config.match(/bundleWGPU:\s*true/g) ?? []).length !== 3) {
				invalidTemplates.push(
					`${templateName}: WGPU must be bundled for macOS, Linux, and Windows`,
				);
			}
			if ((config.match(/bundleCEF:\s*false/g) ?? []).length !== 3) {
				invalidTemplates.push(
					`${templateName}: system webviews must be used on every platform`,
				);
			}

			const tsconfig = JSON.parse(
				readFileSync(join(templateRoot, "tsconfig.json"), "utf8"),
			) as { compilerOptions?: { target?: string } };
			if (tsconfig.compilerOptions?.target !== "ES2021") {
				invalidTemplates.push(
					`${templateName}: TypeScript target must be ES2021`,
				);
			}
		}

		expect(invalidTemplates).toEqual([]);
	});

	test("interactive Odin surfaces pass pointer input through native WGPU views", () => {
		const expectedMasks = new Map([
			[
				"odin-alchemy-wgpu",
				[".topbar", ".material-dock", ".settings", ".stats"],
			],
			["odin-fluid-wgpu", [".topbar", ".control-dock"]],
		]);
		const invalidTemplates: string[] = [];

		for (const [templateName, masks] of expectedMasks) {
			const html = readFileSync(
				join(templatesRoot, templateName, "src", "mainview", "index.html"),
				"utf8",
			);
			const surface = html.match(/<electrobun-wgpu\b[^>]*>/s)?.[0] ?? "";
			if (!/\bpassthrough\b/.test(surface)) {
				invalidTemplates.push(`${templateName}: missing WGPU pointer passthrough`);
			}
			for (const mask of masks) {
				if (!surface.includes(mask)) {
					invalidTemplates.push(`${templateName}: missing native mask ${mask}`);
				}
			}
		}

		expect(invalidTemplates).toEqual([]);
	});

	test("Bunny keeps its native transparent webview onscreen on macOS", () => {
		const bunnyMain = readFileSync(
			join(templatesRoot, "bunny", "src", "bun", "index.ts"),
			"utf8",
		);

		expect(bunnyMain).toMatch(/\btransparent:\s*true\b/);
		expect(bunnyMain).not.toMatch(/\bpassthrough:\s*true\b/);
	});
});

test("mobile examples have their native or Spark entrypoint and the expected UI", async () => {
	for (const id of mobileOnlyTemplateIds) {
		const root = join(templatesRoot, id);
		const { default: { build } } = await import(join(root, "electrobun.config.ts"));
		const native = id === "mobile-zig" || id === "mobile-rust";
		const webview = native || id === "spark-mobile-webview";
		expect(build.mainProcess).toBe(native ? id.slice("mobile-".length) : "spark");
		expect(build.bun).toBeUndefined();
		expect(build.cottontail).toBeUndefined();
		const entry = native ? build.mobile.entrypoint : build.spark.entrypoint;
		expect(entry).toBe(native ? (id === "mobile-zig" ? "src/main.zig" : "src/main.rs") : "main.ts");
		expect(existsSync(join(root, entry))).toBe(true);
		expect(build.spark?.managedUpdateControls).toBeUndefined();
		expect(build.mobile?.webview).toBe(webview ? "index.html" : undefined);
		for (const file of webview ? ["index.html"] : ["view.html", "style.css"]) {
			expect(existsSync(join(root, file))).toBe(true);
		}
		if (id === "spark-mobile-notes") {
			expect(build.mobile.icon).toBe("icon.png");
			expect(existsSync(join(root, build.mobile.icon))).toBe(true);
		}
	}
});

test("JavaScript templates select Cottontail for UI and Bun otherwise, preserving entrypoints", async () => {
   for (const name of templateNames) {
     const configPath = join(templatesRoot, name, "electrobun.config.ts");
     const { default: config } = await import(configPath);
     if (name.startsWith("spark-")) {
       expect(config.build.mainProcess).toBe("spark");
       expect(config.build.spark.entrypoint).toBe("main.ts");
       expect(config.build.spark.managedUpdateControls).toBe(true);
       expect(config.build.bun).toBeUndefined();
       expect(config.build.cottontail).toBeUndefined();
       continue;
     }
     if (["zig", "rust", "go", "odin"].includes(config.build.mainProcess)) continue;
     const runtime = name.startsWith("ui-") ? "cottontail" : "bun";
     expect(config.build.mainProcess).toBe(runtime);
     expect(config.build[runtime === "bun" ? "cottontail" : "bun"]).toBeUndefined();
     expect(existsSync(join(templatesRoot, name, config.build[runtime].entrypoint))).toBe(true);
   }
 });
