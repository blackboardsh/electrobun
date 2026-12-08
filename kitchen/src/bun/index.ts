// Electrobun Kitchen Sink - Integration Test Runner
// Run with: cd /electrobun/package && bun dev

import Electrobun, {
	BrowserWindow,
	BrowserView,
	ApplicationMenu,
	Utils,
	BuildConfig,
	Updater,
} from "electrobun/main";
import { executor } from "../test-framework/executor";
import {
	autoRunExitCode,
	scheduleAutoRunExit,
} from "../test-framework/auto-run-exit";
import { allTests } from "../tests";
import {
	architectureCoverageInventory,
	assertArchitectureResults,
	resolveKitchenCoverage,
	selectArchitectureTests,
} from "../test-framework/architecture-coverage";
import type { TestRunnerRPC, UpdateInfo } from "../test-runner/rpc";
import { mkdir, readFile, writeFile } from "fs/promises";
import { dirname, join } from "path";

console.log("\n");
console.log("╔════════════════════════════════════════════════════════════╗");
console.log("║       Electrobun Integration Test Runner                   ║");
console.log("╠════════════════════════════════════════════════════════════╣");
console.log("║  Run automated tests: Click 'Run All Automated' button    ║");
console.log("║  Run interactive tests: Click 'Run Interactive Tests'     ║");
console.log("║                                                            ║");
console.log("║  Auto-run tests: AUTO_RUN=1 electrobun dev                 ║");
console.log("║                                                            ║");
console.log("║  Results will appear both in the UI and in this terminal  ║");
console.log("╚════════════════════════════════════════════════════════════╝");
console.log("\n");

// Log build configuration
const buildConfig = await BuildConfig.get();
console.log("Build Configuration:");
console.log(`   Default Renderer: ${buildConfig.defaultRenderer}`);
console.log(
	`   Available Renderers: ${buildConfig.availableRenderers.join(", ")}`,
);
console.log("");

type TestRunnerPreferences = {
	searchQuery: string;
};

const testRunnerPreferencesPath = join(
	Utils.paths.userData,
	"test-runner-preferences.json",
);

const loadTestRunnerPreferences = async (): Promise<TestRunnerPreferences> => {
	try {
		const raw = await readFile(testRunnerPreferencesPath, "utf-8");
		const parsed = JSON.parse(raw) as Partial<TestRunnerPreferences>;
		return {
			searchQuery:
				typeof parsed.searchQuery === "string" ? parsed.searchQuery : "",
		};
	} catch {
		return { searchQuery: "" };
	}
};

let testRunnerPreferences: TestRunnerPreferences =
	await loadTestRunnerPreferences();

const saveTestRunnerPreferences = async (
	next: Partial<TestRunnerPreferences>,
): Promise<void> => {
	testRunnerPreferences = {
		...testRunnerPreferences,
		...next,
	};
	await mkdir(dirname(testRunnerPreferencesPath), { recursive: true });
	await writeFile(
		testRunnerPreferencesPath,
		JSON.stringify(testRunnerPreferences, null, 2),
		"utf-8",
	);
};

// Update state
const localInfo = await Updater.getLocalInfo();
let updateState: UpdateInfo = {
	status: "checking",
	currentVersion: localInfo.version,
};

console.log(`Current version: ${localInfo.version} (${localInfo.channel})`);

// Register for granular update status changes
Updater.onStatusChange((entry) => {
	testRunnerWindow?.webview.rpc?.send.updateStatusEntry(entry);
});

// Check for updates
const checkForUpdate = async () => {
	try {
		updateState.status = "checking";
		broadcastUpdateStatus();

		const updateInfo = await Updater.checkForUpdate();

		if (updateInfo.error) {
			console.log(`Update check error: ${updateInfo.error}`);
			updateState.status = "error";
			updateState.error = updateInfo.error;
			broadcastUpdateStatus();
			return;
		}

		if (updateInfo.updateAvailable) {
			console.log(`Update available: ${updateInfo.version}`);
			updateState.status = "update-available";
			updateState.newVersion = updateInfo.version;
			broadcastUpdateStatus();

			// Start downloading
			updateState.status = "downloading";
			broadcastUpdateStatus();

			await Updater.downloadUpdate();

			if (Updater.updateInfo().updateReady) {
				console.log("Update downloaded and ready to install");
				updateState.status = "update-ready";
				broadcastUpdateStatus();
			} else {
				console.log("Update download failed");
				updateState.status = "error";
				updateState.error = "Download failed";
				broadcastUpdateStatus();
			}
		} else {
			console.log("No update available");
			updateState.status = "no-update";
			broadcastUpdateStatus();
		}
	} catch (err: any) {
		console.log(`Update check failed: ${err.message}`);
		updateState.status = "error";
		updateState.error = err.message;
		broadcastUpdateStatus();
	}
};

// Broadcast update status to all windows
// eslint-disable-next-line @typescript-eslint/no-explicit-any
let testRunnerWindow: BrowserWindow<any> | null = null;
const broadcastUpdateStatus = () => {
	testRunnerWindow?.webview.rpc?.send.updateStatus(updateState);
};

// Architecture coverage uses the same definitions and normal ordered executor.
const coverage = resolveKitchenCoverage(process.env, buildConfig.mainProcess ?? "bun");
const registeredTests = coverage === "architecture" ? selectArchitectureTests(allTests) : allTests;
executor.registerTests(registeredTests);
if (coverage === "architecture") {
	console.log(`[kitchen:architecture-selection] ${JSON.stringify({
		...architectureCoverageInventory(registeredTests),
		excludedAutomated: allTests.filter((test) => !test.interactive && !registeredTests.includes(test)).length,
	})}`);
}

// Log test registration
const automated = executor.getAutomatedTests();
const interactive = executor.getInteractiveTests();
console.log(`Registered ${registeredTests.length} tests:`);
console.log(`  - ${automated.length} automated tests`);
console.log(`  - ${interactive.length} interactive tests`);
console.log("");

// Set up the application menu
ApplicationMenu.setApplicationMenu([
	{
		submenu: [{ label: "Quit", role: "quit", accelerator: "q" }],
	},
	{
		label: "Edit",
		submenu: [
			{ role: "undo" },
			{ role: "redo" },
			{ type: "separator" },
			{ role: "cut" },
			{ role: "copy" },
			{ role: "paste" },
			{ role: "selectAll" },
		],
	},
	{
		label: "Tests",
		submenu: [
			{
				label: "Run All Automated",
				action: "run-all-automated",
				accelerator: "CommandOrControl+R",
			},
			{
				label: "Run Interactive Tests",
				action: "run-interactive",
				accelerator: "CommandOrControl+Shift+R",
			},
		],
	},
]);

Electrobun.events.on("application-menu-clicked", async (e) => {
	try {
		if (e.data.action === "run-all-automated") {
			await executor.runAllAutomated();
		} else if (e.data.action === "run-interactive") {
			await executor.runInteractiveTests();
		}
	} catch (error) {
		// Application-menu actions do not have an RPC caller to receive errors.
		// Keep an overlapping shortcut invocation from becoming an unhandled
		// rejection; TestExecutor reports which run is already active.
		console.error("Unable to start test run from application menu:", error);
	}
});

// Create the RPC for the test runner window
const testRunnerRPC = BrowserView.defineRPC<TestRunnerRPC>({
	maxRequestTime: 300000, // 5 minutes for long test runs
	handlers: {
		requests: {
			getTests: () => {
				return executor.getTests().map((t) => ({
					id: t.id,
					name: t.name,
					category: t.category,
					description: t.description,
					instructions: t.instructions,
					interactive: t.interactive,
				}));
			},

			runTest: async ({ testId }) => {
				const test = executor.getTests().find((t) => t.id === testId);
				if (!test) {
					throw new Error(`Test not found: ${testId}`);
				}
				return await executor.runTest(test);
			},

			runAllAutomated: async () => {
				return await executor.runAllAutomated();
			},

			runInteractiveTests: async () => {
				return await executor.runInteractiveTests();
			},

			applyUpdate: () => {
				console.log("Applying update...");
				return Updater.applyUpdate();
			},

			getUpdateStatusHistory: () => {
				return Updater.getStatusHistory();
			},

			clearUpdateStatusHistory: () => {
				Updater.clearStatusHistory();
			},

			getTestRunnerPreferences: () => {
				return testRunnerPreferences;
			},

			setTestRunnerPreferences: async ({ searchQuery }) => {
				await saveTestRunnerPreferences({ searchQuery });
			},
		},
		messages: {
			logToBun: ({ msg }) => {
				console.log("[UI]", msg);
			},
		},
	},
});

// Create the test runner window
testRunnerWindow = new BrowserWindow({
	title: "Electrobun Integration Tests",
	url: "views://test-runner/index.html",
	renderer: buildConfig.defaultRenderer,
	frame: {
		width: 1200,
		height: 800,
		x: 100,
		y: 100,
	},
	rpc: testRunnerRPC,
});

// Keep interactive results visible, but let automated test windows become
// unobscured. Covering them throttles browser timers and animation frames.
if (!process.env["AUTO_RUN"] && !process.env["AUTO_RUN_TEST_NAME"] && !process.env["AUTO_RUN_CATEGORY"]) {
	testRunnerWindow.setAlwaysOnTop(true);
}

// Send build config and update status to the UI when ready
testRunnerWindow.webview.on("dom-ready", () => {
	testRunnerWindow!.webview.rpc?.send.buildConfig({
		defaultRenderer: buildConfig.defaultRenderer,
		availableRenderers: buildConfig.availableRenderers,
		mainProcess: buildConfig.mainProcess ?? "bun",
		bunVersion: buildConfig.mainProcess === "bun" ? Bun.version : undefined,
	});
	// Send current update status
	testRunnerWindow!.webview.rpc?.send.updateStatus(updateState);
});

// Check for updates on startup
checkForUpdate();

// Forward test events to the UI
executor.onEvent((event) => {
	switch (event.type) {
		case "test-started":
			testRunnerWindow.webview.rpc?.send.testStarted({
				testId: event.testId!,
				name: event.name!,
			});
			break;

		case "test-completed":
			testRunnerWindow.webview.rpc?.send.testCompleted({
				testId: event.testId!,
				result: event.result!,
			});
			break;

		case "test-log":
			testRunnerWindow.webview.rpc?.send.testLog({
				testId: event.testId!,
				message: event.message!,
			});
			break;

		case "all-completed":
			testRunnerWindow.webview.rpc?.send.allCompleted({
				results: event.results!,
			});
			break;

	}
});

// Handle window close
// testRunnerWindow.on("close", () => {
//   console.log("\nTest runner closed. Exiting...\n");
//   Utils.quit();
// });

// Print instructions
console.log("Test Runner window opened.");
console.log(
	"Press Cmd+R to run all automated tests, or use the buttons in the UI.\n",
);

// Auto-run tests if AUTO_RUN environment variable is set
// Usage: AUTO_RUN=1 electrobun dev
const autoRun = !!process.env["AUTO_RUN"];
if (autoRun) {
	console.log("Auto-running automated tests in 3 seconds...\n");
	setTimeout(async () => {
		let exitCode = 1;
		try {
			const results = await executor.runAllAutomated();
			if (coverage === "architecture") {
				assertArchitectureResults(registeredTests, results, buildConfig.availableRenderers);
				console.log(`[kitchen:architecture-results] ${JSON.stringify({
					count: results.length,
					passed: results.filter((result) => result.status === "passed").length,
					skipped: results.filter((result) => result.status === "skipped").length,
				})}`);
			}
			exitCode = autoRunExitCode(results);
		} catch (error) {
			console.error("Auto-run failed unexpectedly:", error);
		}

		console.log(`\nAuto-run complete. Exiting with code ${exitCode}...`);
		// Give final logs time to flush, then use graceful native cleanup.
		scheduleAutoRunExit(exitCode, Utils.quit);
	}, 3000);
}

const autoRunTestName = process.env["AUTO_RUN_TEST_NAME"];
if (autoRunTestName) {
	console.log(`Auto-running test "${autoRunTestName}" in 2 seconds...\n`);
	setTimeout(async () => {
		const test = executor
			.getTests()
			.find((candidate) => candidate.name === autoRunTestName);
		if (!test) {
			console.error(`Failed to find test "${autoRunTestName}"`);
			scheduleAutoRunExit(1, Utils.quit);
			return;
		}
		let exitCode = 1;
		try {
			const result = await executor.runTest(test);
			exitCode = autoRunExitCode([result]);
		} catch (error) {
			console.error("Auto-run test failed unexpectedly:", error);
		}
		console.log(`\nAuto-run test complete. Exiting with code ${exitCode}...`);
		scheduleAutoRunExit(exitCode, Utils.quit);
	}, 2000);
}

// Usage: AUTO_RUN_CATEGORY="Native UI" hutch dev
const autoRunCategory = process.env["AUTO_RUN_CATEGORY"];
if (autoRunCategory) {
	console.log(`Auto-running "${autoRunCategory}" tests in 2 seconds...\n`);
	setTimeout(async () => {
		let exitCode = 1;
		try {
			const results = [];
			for (const test of executor.getTests()) {
				if (test.category !== autoRunCategory || test.interactive) continue;
				results.push(await executor.runTest(test));
			}
			exitCode = results.length ? autoRunExitCode(results) : 1;
		} catch (error) {
			console.error("Auto-run category failed unexpectedly:", error);
		}
		console.log(`\nAuto-run category complete. Exiting with code ${exitCode}...`);
		scheduleAutoRunExit(exitCode, Utils.quit);
	}, 2000);
}

const autoRunWgpu = !!process.env["AUTO_RUN_WGPU"];
if (autoRunWgpu && !autoRunTestName) {
	console.log("Auto-running WGPU native cube playground in 2 seconds...\n");
	setTimeout(async () => {
		const test = executor
			.getTests()
			.find((candidate) => candidate.name === "WGPUView native cube");
		if (!test) {
			console.error('Failed to find "WGPUView native cube" test');
			return;
		}
		await executor.runTest(test);
	}, 2000);
}
