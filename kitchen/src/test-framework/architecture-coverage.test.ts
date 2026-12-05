import { describe, expect, test } from "bun:test";
import {
	ARCHITECTURE_CATEGORIES,
	ARCHITECTURE_GPU_TESTS,
	ARCHITECTURE_REQUIRED_TESTS,
	architectureCoverageInventory,
	assertArchitectureResults,
	resolveKitchenCoverage,
	selectArchitectureTests,
} from "./architecture-coverage";
import { groupAutomatedTestsForRun } from "../test-runner/test-order";
import type { TestDefinition, TestResult } from "./types";

const definition = (name: string, category = "RPC", extra: Partial<TestDefinition> = {}): TestDefinition => ({
	id: name, name, category, interactive: false, timeout: 1234,
	run: async () => {}, ...extra,
});

// A contract fixture intentionally independent of the native SDK: these tests
// exercise lost registrations/results and preserve executable test identities.
function inventory(): TestDefinition[] {
	return [
		...ARCHITECTURE_REQUIRED_TESTS.map((name) => definition(name,
			ARCHITECTURE_GPU_TESTS.includes(name as typeof ARCHITECTURE_GPU_TESTS[number]) ? "WebGPU" : "RPC")),
		...ARCHITECTURE_CATEGORIES.map((category) => definition(`category ${category}`, category)),
		definition("Pure updater metadata", "Updater"),
		definition("Additional graphics API", "WebGPU"),
		definition("Manual native UI demo", "Native UI", { interactive: true }),
	];
}

const passed = (tests: readonly TestDefinition[]): TestResult[] => tests.map((test) => ({
	testId: test.id, name: test.name, status: "passed",
}));

describe("architecture coverage configuration", () => {
	test("leaves default and explicit full coverage available for local use", () => {
		expect(resolveKitchenCoverage({}, "bun")).toBe("full");
		expect(resolveKitchenCoverage({ ELECTROBUN_KITCHEN_COVERAGE: "full" }, "cottontail")).toBe("full");
	});
	test("requires the Bun automated suite and rejects competing selectors or a typo", () => {
		const environment = { ELECTROBUN_KITCHEN_COVERAGE: "architecture", AUTO_RUN: "1" };
		expect(resolveKitchenCoverage(environment, "bun")).toBe("architecture");
		expect(() => resolveKitchenCoverage(environment, "cottontail")).toThrow("Bun main process");
		expect(() => resolveKitchenCoverage({ ...environment, AUTO_RUN: "" }, "bun")).toThrow("AUTO_RUN=1");
		for (const selector of ["AUTO_RUN_TEST_NAME", "AUTO_RUN_CATEGORY", "AUTO_RUN_WGPU"]) {
			expect(() => resolveKitchenCoverage({ ...environment, [selector]: "selected" }, "bun")).toThrow(selector);
		}
		expect(() => resolveKitchenCoverage({ ELECTROBUN_KITCHEN_COVERAGE: "architectue" }, "bun")).toThrow("Unknown Kitchen coverage");
	});
});

describe("architecture test registration", () => {
	test("keeps whole boundary categories and only the explicit strict graphics cases", () => {
		const tests = inventory();
		const newSecurityTest = definition("New sandbox regression", "Sandbox");
		tests.push(newSecurityTest);
		const selected = selectArchitectureTests(tests);
		expect(selected).toContain(newSecurityTest);
		for (const name of ARCHITECTURE_GPU_TESTS) expect(selected.some((test) => test.name === name)).toBe(true);
		expect(selected.some((test) => test.name === "Pure updater metadata")).toBe(false);
		expect(selected.some((test) => test.name === "Additional graphics API")).toBe(false);
		expect(selected.some((test) => test.interactive)).toBe(false);
		expect(architectureCoverageInventory(selected).count).toBe(selected.length);
	});
	test("cannot silently pass after a critical name, category, or automated registration disappears", () => {
		expect(() => selectArchitectureTests([])).toThrow("no automated tests");
		for (const name of ARCHITECTURE_REQUIRED_TESTS) {
			expect(() => selectArchitectureTests(inventory().filter((test) => test.name !== name))).toThrow(name);
			expect(() => selectArchitectureTests(inventory().map((test) => test.name === name ? { ...test, interactive: true } : test))).toThrow(name);
		}
		expect(() => selectArchitectureTests(inventory().filter((test) => test.category !== "Sandbox"))).toThrow("category: Sandbox");
		expect(() => selectArchitectureTests([...inventory(), definition(ARCHITECTURE_REQUIRED_TESTS[0])])).toThrow("Duplicate architecture test");
		expect(() => selectArchitectureTests([...inventory(), definition("New ABI tests", "New boundary")])).toThrow("Unclassified architecture test category");
	});
	test("preserves definitions, deadlines and the executor's automatedFirst/category ordering", () => {
		const tests = inventory();
		const fullscreen = tests.find((test) => test.name === "Window fullscreen toggle")!;
		fullscreen.automatedFirst = true;
		fullscreen.category = "BrowserWindow";
		tests.unshift(definition("Earlier unrelated updater", "Updater"));
		const original = [...tests];
		const selected = selectArchitectureTests(tests);
		const ids = new Set(selected.map((test) => test.id));
		const runOrder = (definitions: readonly TestDefinition[]) => groupAutomatedTestsForRun(definitions).flatMap((group) => group.tests);
		expect(runOrder(selected)).toEqual(runOrder(tests).filter((test) => ids.has(test.id)));
		expect(runOrder(selected)[0]).toBe(fullscreen);
		expect(tests).toEqual(original);
		for (const test of selected) {
			expect(test).toBe(original.find((candidate) => candidate.id === test.id)!);
			expect(test.timeout).toBe(1234);
		}
	});
});

describe("architecture result completeness", () => {
	test("requires every selected test exactly once with matching identity", () => {
		const tests = selectArchitectureTests(inventory());
		const results = passed(tests);
		expect(() => assertArchitectureResults(tests, results, ["native"], "linux")).not.toThrow();
		expect(() => assertArchitectureResults(tests, results.slice(1), ["native"], "linux")).toThrow("Incomplete");
		expect(() => assertArchitectureResults([], [], ["native"], "linux")).toThrow("Incomplete");
		const duplicate = [...results]; duplicate[1] = duplicate[0]!;
		expect(() => assertArchitectureResults(tests, duplicate, ["native"], "linux")).toThrow("duplicate");
		const renamed = results.map((result, index) => index ? result : { ...result, name: "unrelated test" });
		expect(() => assertArchitectureResults(tests, renamed, ["native"], "linux")).toThrow("Unexpected");
	});
	test("rejects failed, pending and undeclared skipped results including strict GPU tests", () => {
		const tests = selectArchitectureTests(inventory());
		for (const status of ["failed", "pending", "running", "skipped"] as const) {
			const results = passed(tests).map((result) => result.name === ARCHITECTURE_GPU_TESTS[0] ? { ...result, status } : result);
			expect(() => assertArchitectureResults(tests, results, ["native"], "linux")).toThrow("expected pass");
		}
	});
	test("allows only existing platform/renderer skips and refuses an entirely skipped suite", () => {
		const tests = [
			definition("native", "RPC"),
			definition("windows", "WebView2 Initialization", { requires: { platform: "win32" } }),
			definition("CEF", "CEF", { requires: { renderer: "cef" } }),
		];
		const results = passed(tests).map((result, index): TestResult => ({ ...result, status: index ? "skipped" : "passed" }));
		expect(() => assertArchitectureResults(tests, results, ["native"], "linux")).not.toThrow();
		expect(() => assertArchitectureResults(tests, results, ["native", "cef"], "win32")).toThrow("expected pass");
		expect(() => assertArchitectureResults(tests.slice(1), results.slice(1), ["native"], "linux")).toThrow("no passing runnable tests");
	});
});
