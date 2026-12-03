import { getTestSkipReason } from "./requirements.ts";
import type { TestDefinition, TestResult, WindowRenderer } from "./types";

// Secondary architectures retain the native/browser boundaries. Keep entire
// stateful categories: a standalone sandbox test has passed where the full
// sequence failed. This subset preserves their relative order, but is not a
// substitute for the complete suite on the primary architectures.
// Utils/Updater metadata, Tray/Dock/Shortcuts API matrices and extra GPU API
// cases remain in those full suites. All-platform desktop smoke retains real
// OS input coverage; it does not replace the omitted Tray/Shortcuts API checks.
export const ARCHITECTURE_CATEGORIES = [
	"BrowserView", "RPC", "BrowserWindow", "Navigation", "Screen", "Session",
	"CEF", "macOS CEF", "Events", "Preload", "Sandbox", "Webview Tag",
	"Runtime", "Native UI", "Protocols", "WebView2 Initialization", "WGPU",
] as const;

export const ARCHITECTURE_GPU_TESTS = [
	"WebGPU adapter: same-size reconfiguration preserves requested texture usage",
	"Three adapter: upstream WebGPURenderer constructor and native frame",
	"Babylon adapter: embedded view renders before and after resize",
	"WebGPU adapter: depth attachment render pass",
] as const;

const excludedCategories = new Set([
	"Utils", "Updater", "Tray", "Dock", "Shortcuts (Automated)",
]);

// Names pin the critical assertions as well as their surrounding categories.
// Renaming/removing one requires an explicit coverage decision, not a green
// run of whatever happens to remain after a filter.
export const ARCHITECTURE_REQUIRED_TESTS = [
	"Webview tag BrowserView created event",
	"bun to webview: request with response",
	"webview to bun: request with response",
	"RPC native Unicode survives idle round trips",
	"RPC large payload transfer",
	"RPC stress: native burst delivery",
	"RPC stress: native fallback to socket transition",
	"RPC stress: native steady socket delivery",
	"Window native viewport is correct before first resize",
	"Window fullscreen toggle",
	"Window fullscreen toggle with hidden titlebar",
	"Window close event",
	"Window will-close can veto user close",
	"loadURL", "loadHTML", "Navigation rules - allowlist", "Navigation rules - block",
	"will-navigate event with response control",
	"WebKit cookie attributes survive the native SDK",
	"WebView2 cookies preserve values and partition isolation",
	"CEF OPFS persistent partitions and isolation",
	"Window close fires per-window handler before global",
	"Preload script with data URL", "Preload script DOM manipulation",
	"Sandboxed iframe cannot call native bridges",
	"Sandbox mode - RPC is disabled", "Non-sandbox mode - RPC works",
	"Webview tag queues navigation during multi-instance initialization",
	"Packaged JavaScript runtime matches the selected main process",
	"Native UI: closing a mounted window preserves the other windows",
	"Native UI: pointer events, hover and :active styles",
	"Native UI: text input, editing keys and onInput",
	"Native UI: keyboard focus order and activation",
	"Native UI: native views anchored to elements follow layout",
	"appdata protocol allows access", "appdata protocol denies access",
	"WebView2 applies pre-controller bounds and reveal",
	"WebView2 owns and presents restored overlapping children",
	"WGPU FFI smoke test",
	...ARCHITECTURE_GPU_TESTS,
] as const;

export type KitchenCoverage = "full" | "architecture";

export function resolveKitchenCoverage(
	environment: Record<string, string | undefined>,
	mainProcess: string,
): KitchenCoverage {
	const coverage = environment["ELECTROBUN_KITCHEN_COVERAGE"] || "full";
	if (coverage !== "full" && coverage !== "architecture") {
		throw new Error(`Unknown Kitchen coverage: ${coverage}`);
	}
	if (coverage === "architecture") {
		if (mainProcess !== "bun" || environment["AUTO_RUN"] !== "1") {
			throw new Error("Architecture coverage requires the Bun main process and AUTO_RUN=1");
		}
		for (const selector of ["AUTO_RUN_TEST_NAME", "AUTO_RUN_CATEGORY", "AUTO_RUN_WGPU"]) {
			if (environment[selector]) throw new Error(`Architecture coverage cannot combine with ${selector}`);
		}
	}
	return coverage;
}

type CoverageTest = Pick<TestDefinition, "id" | "name" | "category" | "interactive" | "requires">;

export function selectArchitectureTests<T extends CoverageTest>(tests: readonly T[]): T[] {
	const categories = new Set<string>(ARCHITECTURE_CATEGORIES);
	const gpuNames = new Set<string>(ARCHITECTURE_GPU_TESTS);
	for (const test of tests) {
		if (!test.interactive && !categories.has(test.category) &&
			!excludedCategories.has(test.category) && !["WebGPU", "Babylon"].includes(test.category)) {
			throw new Error(`Unclassified architecture test category: ${test.category}`);
		}
	}
	const selected = tests.filter((test) => !test.interactive &&
		(categories.has(test.category) || gpuNames.has(test.name)));
	if (!selected.length) throw new Error("Architecture coverage selected no automated tests");
	const names = new Set<string>();
	const ids = new Set<string>();
	for (const test of selected) {
		if (names.has(test.name) || ids.has(test.id)) {
			throw new Error(`Duplicate architecture test: ${test.name} (${test.id})`);
		}
		names.add(test.name);
		ids.add(test.id);
	}
	for (const category of ARCHITECTURE_CATEGORIES) {
		if (!selected.some((test) => test.category === category)) {
			throw new Error(`Missing architecture test category: ${category}`);
		}
	}
	for (const name of ARCHITECTURE_REQUIRED_TESTS) {
		if (!names.has(name)) throw new Error(`Missing required architecture test: ${name}`);
	}
	// Filtering, without sorting or cloning, preserves test identity, assertions,
	// deadlines, category order and automatedFirst for the normal executor.
	return selected;
}

export function architectureCoverageInventory(tests: readonly CoverageTest[]) {
	return {
		count: tests.length,
		categories: [...new Set(tests.map((test) => test.category))].map((category) => ({
			category,
			count: tests.filter((test) => test.category === category).length,
		})),
		names: tests.map((test) => test.name),
	};
}

export function assertArchitectureResults(
	tests: readonly TestDefinition[],
	results: readonly TestResult[],
	availableRenderers: readonly WindowRenderer[],
	platform: string = process.platform,
): void {
	if (!tests.length || results.length !== tests.length) {
		throw new Error(`Incomplete architecture coverage: ${results.length}/${tests.length} results`);
	}
	const byId = new Map(tests.map((test) => [test.id, test]));
	const seen = new Set<string>();
	let passed = 0;
	for (const result of results) {
		const test = byId.get(result.testId);
		if (!test || seen.has(result.testId) || result.name !== test.name) {
			throw new Error(`Unexpected or duplicate architecture result: ${result.name} (${result.testId})`);
		}
		seen.add(result.testId);
		const skipReason = getTestSkipReason(test, availableRenderers, platform);
		if (skipReason ? result.status !== "skipped" : result.status !== "passed") {
			throw new Error(`Architecture test ${test.name}: expected ${skipReason ? `skip (${skipReason})` : "pass"}, got ${result.status}`);
		}
		if (result.status === "passed") passed += 1;
	}
	if (!passed) throw new Error("Architecture coverage has no passing runnable tests");
}
