// @hutch cli=0.32.0-canary.13 cottontail=0.7.3

// Kitchen tooling uses Hutch's Bun runner, except for the node:test suites.
const tooling = [
	"hutch test scripts/kitchen-matrix.test.ts",
	"hutch test src/test-framework/auto-run-exit.test.ts src/test-framework/architecture-coverage.test.ts",
	"hutch test src/test-framework/exclusive-run.test.ts",
	"hutch test src/test-framework/test-deadline.test.ts",
	"hutch test src/test-framework/native-auto-run-exit.test.ts",
	"hutch test src/test-framework/requirements.test.ts",
	"hutch test src/test-framework/window-observation.test.ts src/test-framework/window-diagnostics.test.ts",
	"hutch test src/tests/navigation-observations.test.ts",
	"hutch test src/tests/rpc-stress-diagnostics.test.ts",
	"hutch test src/tests/rpc-harness-readiness.test.ts",
	"hutch test src/test-runner/test-summary.test.ts",
	"node --experimental-strip-types --test src/test-runner/interactive-contract.test.ts src/test-runner/test-order.test.ts",
	"node --test scripts/package-boundary.test.mjs scripts/zig-observations.test.mjs",
	"hutch check:zig-mirrors",
	"hutch check:odin-mirrors",
].join(" && ");

export default {
	electrobun: {
		version: "2.0.9-beta.63",
	},
	packageManager: "npm",
	scripts: {
		install: ["hutch", "pm", "ci"],
		start: ["hutch", "electrobun", "run"],
		dev: ["hutch", "electrobun", "dev"],
		matrix: ["hutch", "scripts/kitchen-matrix.ts"],
		"matrix:full": ["hutch", "scripts/kitchen-matrix.ts", "--full"],
		"matrix:test": ["hutch", "test", "scripts/kitchen-matrix.test.ts"],
		"package-boundary:test": [
			"node",
			"--test",
			"scripts/package-boundary.test.mjs",
		],
		"test:rust-webview-observations": ["node", "scripts/test-rust-webview-observations.mjs"],
		"test:go-webview-observations": ["node", "scripts/test-go-webview-observations.mjs"],
		"test:zig-webview-observations": ["node", "scripts/test-zig-webview-observations.mjs"],
		"test:odin-window-size-observation": ["node", "scripts/test-odin-window-size-observation.mjs"],
		"check:zig-mirrors": ["hutch", "scripts/check-zig-test-mirrors.ts"],
		"check:odin-mirrors": ["hutch", "scripts/check-odin-test-mirrors.ts"],
		"test:tooling":
			`${tooling} && hutch test:rust-webview-observations && hutch test:go-webview-observations && hutch test:zig-webview-observations && hutch test:odin-window-size-observation`,
		// Release builds run the three standalone callback fixtures on all six targets.
		"test:tooling:release-vm": `${tooling} && hutch test:odin-window-size-observation`,
		"build:canary":
			"cd ../package && hutch build:release && cd ../kitchen && hutch electrobun build --env=canary",
		"build:stable":
			"cd ../package && hutch build:release && cd ../kitchen && hutch electrobun build --env=stable",
		"start:canary": ["hutch", "electrobun", "dev", "--env=canary"],
	},
};
