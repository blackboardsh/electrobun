import { resolve } from "node:path";
import {
	resolveHutchBinary,
	runCommandWithSignalForwarding,
	type DevCommand,
} from "./dev";
import { createTestRunDiagnostics } from "./test-run-diagnostics.mjs";

export const releaseCheckTasks = [
	["Clean template artifacts", "clean:templates"],
	["Headless desktop SDK contracts", "test:desktop-contracts"],
	["Typecheck", "typecheck"],
	["Kitchen typecheck", "typecheck:kitchen"],
	["Kitchen artifact contract tests", "test:kitchen-artifacts"],
	["Development command tests", "dev:test"],
	["Core host transport tests", "test:core-host-transport"],
	["Core synchronization stress", "test:core-synchronization"],
	["Windows Threaded shutdown stress", "test:windows-threaded-shutdown"],
	["WebView2 lifecycle source contracts", "test:webview2-lifecycle"],
	["Native symbol contract tests", "test:native-symbol-contract"],
	["Native devkit manifest tests", "test:devkit-manifest"],
	["Version bump tests", "test:version-bump"],
	["Template tests", "test:templates"],
	["Odin template tests", "test:odin-templates"],
	["Template publisher tests", "test:template-publisher"],
	["Signing tests", "test:signing"],
	["Deployment target tests", "test:deployment-target"],
	["Linux ABI tests", "test:linux-abi"],
	["Installer UI tests", "test:installer-ui"],
	["Updater unit tests", "test:updater-unit"],
	["npm bootstrap tests", "test:npm-bootstrap"],
	["Release notes tests", "test:release-notes"],
] as const;

export type CheckSuite = "release" | "release-vm" | "architecture" | "dev" | "templates";
type ReleaseCheckSuite = Exclude<CheckSuite, "dev" | "templates">;

// Secondary architectures still execute the native transport, synchronization,
// ABI and packaging contracts. Shared source/tooling checks remain in release.
const architectureCheckTaskNames = new Set<(typeof releaseCheckTasks)[number][1]>([
	"test:core-host-transport",
	"test:core-synchronization",
	"test:windows-threaded-shutdown",
	"test:native-symbol-contract",
	"test:devkit-manifest",
	"test:signing",
	"test:deployment-target",
	"test:linux-abi",
]);

type CreateCheckCommandsOptions = {
	hutchBinary: string;
	packageDir: string;
};

export type CheckFailure = {
	command: DevCommand;
	error: unknown;
};

type CommandRunner = (command: DevCommand) => Promise<void>;
type FailureReporter = (failure: CheckFailure) => void;

export function createReleaseCheckCommands({
	hutchBinary,
	packageDir,
	suite = "release",
}: CreateCheckCommandsOptions & { suite?: ReleaseCheckSuite }): DevCommand[] {
	let tasks: readonly (typeof releaseCheckTasks)[number][];
	switch (suite) {
		case "release":
			tasks = releaseCheckTasks;
			break;
		case "release-vm":
			// test:vm runs the updater checks directly and includes every
			// headless desktop contract in the full test:unit stage.
			tasks = releaseCheckTasks.filter(([, task]) =>
				task !== "test:updater-unit" && task !== "test:desktop-contracts");
			break;
		case "architecture":
			tasks = releaseCheckTasks.filter(([, task]) => architectureCheckTaskNames.has(task));
			break;
		default:
			throw new Error(`Unknown release check suite: ${suite}`);
	}
	return tasks.map(([label, task]) => ({
		label,
		command: hutchBinary,
		args: [task],
		cwd: packageDir,
	}));
}

export function createDevTestCommands({
	hutchBinary,
	packageDir,
}: CreateCheckCommandsOptions): DevCommand[] {
	return [
		{
			label: "Development command plan tests",
			command: hutchBinary,
			args: ["scripts/dev.test.ts"],
			cwd: packageDir,
		},
		{
			label: "Development template plan tests",
			command: hutchBinary,
			args: ["scripts/dev-template.test.ts"],
			cwd: packageDir,
		},
		{
			label: "Template artifact cleanup tests",
			command: "node",
			args: ["--test", "scripts/clean-template-artifacts.test.mjs"],
			cwd: packageDir,
		},
		{
			label: "Runtime test wrapper tests",
			command: "node",
			args: [
				"--test",
				"scripts/run-cottontail-test.test.mjs",
				"scripts/run-bun-test.test.mjs",
				"scripts/dev-output.test.mjs",
				"scripts/hutch-launcher.test.mjs",
				"scripts/test-run-diagnostics.test.mjs",
				"scripts/test-linux-cef-lifecycle.test.mjs",
				"scripts/core-architecture-coverage.test.mjs",
				"scripts/windows-core-fixtures.test.mjs",
				"scripts/native-sdk-architecture-policy.test.mjs",
				"scripts/test-native-sdk-architecture.test.mjs",
				"scripts/verify-architecture-devkit.test.mjs",
				"src/browser/hop/test-core-surface.mjs",
			],
			cwd: packageDir,
		},
		{
			label: "Release check runner tests",
			command: hutchBinary,
			args: ["scripts/check-release.test.ts"],
			cwd: packageDir,
		},
	];
}

export function createTemplateTestCommands({
	packageDir,
}: CreateCheckCommandsOptions): DevCommand[] {
	return [
		{
			label: "Bun template tests",
			command: "node",
			args: [
				"scripts/run-bun-test.js",
				"../templates/template-manifests.test.ts",
				"../templates/all-template-orchestrator.test.ts",
				"../templates/remote-web-app.test.ts",
				"src/shared/ui-color-picker.test.ts",
			],
			cwd: packageDir,
		},
		{
			label: "Vite devkit resolution tests",
			command: "node",
			args: ["--test", "../templates/vite-devkit-resolution.test.mjs"],
			cwd: packageDir,
		},
		{
			label: "Published template acceptance harness tests",
			command: "node",
			args: ["--test", "../scripts/accept-published-template.test.mjs"],
			cwd: packageDir,
		},
		{
			label: "Bunny optional WebGL effect tests",
			command: "node",
			args: ["--test", "../scripts/bunny-spark.test.mjs"],
			cwd: packageDir,
		},
	];
}

function errorStatus(error: unknown): number | null {
	const status = (error as { status?: unknown })?.status;
	return typeof status === "number" && Number.isInteger(status) ? status : null;
}

function defaultFailureReporter(failure: CheckFailure): void {
	const detail =
		failure.error instanceof Error
			? failure.error.message
			: String(failure.error);
	console.error(
		`[check:release] ${failure.command.label} failed; continuing with the remaining checks.\n${detail}`,
	);
}

export async function runCheckCommands(
	commands: DevCommand[],
	runCommand: CommandRunner = runCommandWithSignalForwarding,
	reportFailure: FailureReporter = defaultFailureReporter,
): Promise<CheckFailure[]> {
	const failures: CheckFailure[] = [];
	for (const command of commands) {
		try {
			await runCommand(command);
		} catch (error) {
			const status = errorStatus(error);
			if (status === 130 || status === 143) throw error;
			const failure = { command, error };
			failures.push(failure);
			reportFailure(failure);
		}
	}
	return failures;
}

export function checkExitCode(failures: readonly CheckFailure[]): 0 | 1 {
	return failures.length === 0 ? 0 : 1;
}

export function parseSuite(value: string | undefined): CheckSuite {
	if (value === undefined || value === "release") return "release";
	if (value === "release-vm" || value === "architecture" || value === "dev" || value === "templates") return value;
	throw new Error(`Unknown check suite: ${value}`);
}

export function createCheckCommands(suite: CheckSuite, options: CreateCheckCommandsOptions): DevCommand[] {
	if (suite === "dev") return createDevTestCommands(options);
	if (suite === "templates") return createTemplateTestCommands(options);
	return createReleaseCheckCommands({ ...options, suite });
}

async function main(): Promise<void> {
	const packageDir = resolve(import.meta.dirname, "..");
	const hutchBinary = resolveHutchBinary(packageDir);
	const suite = parseSuite(process.argv[2]);
	const options = { hutchBinary, packageDir };
	const commands = createCheckCommands(suite, options);
	const diagnostics = createTestRunDiagnostics(`check-${suite}`, commands);
	console.log(`[check:release] Logs and runtime details: ${diagnostics.summaryPath}`);
	let failures: CheckFailure[];
	try {
		failures = await runCheckCommands(commands, (command) =>
			diagnostics.run(command, runCommandWithSignalForwarding),
		);
		diagnostics.finish(failures);
	} catch (error) {
		diagnostics.finish([], error);
		console.error(`[check:release] Logs and runtime details: ${diagnostics.summaryPath}`);
		throw error;
	}

	if (checkExitCode(failures) === 0) {
		console.log(`[check:release] All ${suite} checks passed.`);
		return;
	}

	console.error(
		`[check:release] ${failures.length} of ${commands.length} ${suite} checks failed:\n${failures
			.map((failure) => `  - ${failure.command.label}`)
			.join("\n")}\n[check:release] Logs and runtime details: ${diagnostics.summaryPath}`,
	);
	process.exitCode = checkExitCode(failures);
}

if (import.meta.main) {
	main().catch((error) => {
		console.error(error instanceof Error ? error.message : String(error));
		process.exitCode = errorStatus(error) ?? 1;
	});
}
