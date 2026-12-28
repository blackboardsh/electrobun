import { readFileSync } from "node:fs";
import {
	checkExitCode,
	createCheckCommands,
	createDevTestCommands,
	createReleaseCheckCommands,
	createTemplateTestCommands,
	releaseCheckTasks,
	parseSuite,
	runCheckCommands,
} from "./check-release.ts";

function assert(condition: unknown, message: string): asserts condition {
	if (!condition) throw new Error(message);
}

function assertArray(
	actual: readonly string[],
	expected: readonly string[],
	message: string,
): void {
	assert(
		JSON.stringify(actual) === JSON.stringify(expected),
		`${message}: expected ${JSON.stringify(expected)}, received ${JSON.stringify(actual)}`,
	);
}

const hutchConfig = readFileSync(
	new URL("../hutch.config.ts", import.meta.url),
	"utf8",
);
assert(
	/"check:release":\s*\["hutch", "scripts\/check-release\.ts"\]/.test(
		hutchConfig,
	),
	"check:release should use the failure-collecting runner",
);
assert(
	/"dev:test":\s*\["hutch", "scripts\/check-release\.ts", "dev"\]/.test(
		hutchConfig,
	),
	"dev:test should use the failure-collecting runner",
);
assert(
	/"test:templates":\s*\["hutch", "scripts\/check-release\.ts", "templates"\]/.test(
		hutchConfig,
	),
	"test:templates should use the failure-collecting runner",
);

const expectedReleaseTasks = [
	"clean:templates",
	"test:desktop-contracts",
	"typecheck",
	"typecheck:kitchen",
	"test:kitchen-artifacts",
	"dev:test",
	"test:core-host-transport",
	"test:core-synchronization",
	"test:windows-threaded-shutdown",
	"test:webview2-lifecycle",
	"test:native-symbol-contract",
	"test:devkit-manifest",
	"test:version-bump",
	"test:templates",
	"test:odin-templates",
	"test:template-publisher",
	"test:signing",
	"test:deployment-target",
	"test:linux-abi",
	"test:installer-ui",
	"test:updater-unit",
	"test:npm-bootstrap",
	"test:release-notes",
] as const;
assertArray(
	releaseCheckTasks.map(([, task]) => task),
	expectedReleaseTasks,
	"Release check task order",
);

const options = {
	hutchBinary: "hutch",
	packageDir: "C:\\work tree\\electrobun\\package",
};
const releaseCommands = createReleaseCheckCommands(options);
assertArray(
	releaseCommands.map((command) => command.args[0] ?? ""),
	expectedReleaseTasks,
	"Release check command order",
);

assert(parseSuite(undefined) === "release", "The default suite must retain all release checks");
assertArray(
	createCheckCommands(parseSuite("release"), options).map((command) => command.args[0] ?? ""),
	expectedReleaseTasks,
	"Explicit release selection must retain all release checks",
);
const vmCommands = createCheckCommands(parseSuite("release-vm"), options);
assertArray(
	vmCommands.map((command) => command.args[0] ?? ""),
	expectedReleaseTasks.filter((task) => task !== "test:updater-unit" && task !== "test:desktop-contracts"),
	"VM release checks omit only the tasks already covered by test:unit and test:updater-unit",
);
const architectureCommands = createCheckCommands(parseSuite("architecture"), options);
assertArray(
	architectureCommands.map((command) => command.args[0] ?? ""),
	[
		"test:core-host-transport",
		"test:core-synchronization",
		"test:windows-threaded-shutdown",
		"test:native-symbol-contract",
		"test:devkit-manifest",
		"test:signing",
		"test:deployment-target",
		"test:linux-abi",
	],
	"Architecture checks must retain native execution and binary contracts in release order",
);
for (const commands of [vmCommands, architectureCommands]) {
	assert(commands.every((command) => command.command === options.hutchBinary &&
		command.cwd === options.packageDir && command.args.length === 1),
		"Selected checks must use the configured Hutch and package directory");
	for (const task of ["test:core-synchronization", "test:windows-threaded-shutdown"]) {
		assert(commands.filter((command) => command.args[0] === task).length === 1,
			`${task} must run exactly once within each VM check suite`);
	}
}
for (const value of ["", "release_vm", "architecture-extra", "--architecture"]) {
	let rejected = false;
	try { parseSuite(value); } catch { rejected = true; }
	assert(rejected, `Unknown suite ${JSON.stringify(value)} must fail closed`);
}

const devCommands = createDevTestCommands(options);
assert(
	devCommands.some(({ args }) => args.includes("--test") && args.includes("scripts/verify-architecture-devkit.test.mjs") &&
		args.includes("src/browser/hop/test-core-surface.mjs")),
	"The release preflight must exercise both the devkit and public Core inventories",
);
assert(devCommands.length === 5, "dev:test should expose five independent checks");
assertArray(
	devCommands.map((command) => command.args.at(-1) ?? ""),
	[
		"scripts/dev.test.ts",
		"scripts/dev-template.test.ts",
		"scripts/clean-template-artifacts.test.mjs",
		"src/browser/hop/test-core-surface.mjs",
		"scripts/check-release.test.ts",
	],
	"Development test command order",
);
assert(
	devCommands.some((command) => command.args.includes("scripts/dev-output.test.mjs")),
	"dev:test should exercise real subprocess output capture and signal forwarding",
);
assert(
	devCommands.some((command) => command.args.includes("scripts/hutch-launcher.test.mjs")),
	"dev:test should exercise Hutch launcher and architecture handoff",
);
assertArray(
	createCheckCommands(parseSuite("dev"), options).map((command) => command.label),
	devCommands.map((command) => command.label),
	"The dev suite must preserve its existing dispatch",
);

const templateCommands = createTemplateTestCommands(options);
assert(
	templateCommands.length === 4,
	"test:templates should expose four independent checks",
);
assert(
	templateCommands.some((command) => command.command === "node" &&
		command.args.includes("../scripts/bunny-spark.test.mjs")),
	"test:templates should exercise the actual Bunny renderer with failed and healthy WebGL",
);
assertArray(
	createCheckCommands(parseSuite("templates"), options).map((command) => command.label),
	templateCommands.map((command) => command.label),
	"The template suite must preserve its existing dispatch",
);

const attempted: string[] = [];
const failures = await runCheckCommands(
	releaseCommands,
	async (command) => {
		attempted.push(command.label);
		if (command === releaseCommands[0] || command === releaseCommands[5]) {
			throw new Error(`${command.label} failed`);
		}
	},
	() => {},
);
assertArray(
	attempted,
	releaseCommands.map((command) => command.label),
	"The release runner should attempt every check after failures",
);
assert(failures.length === 2, "The release runner should collect every failure");
assert(checkExitCode(failures) === 1, "Any failure should produce a nonzero exit");
assert(checkExitCode([]) === 0, "No failures should produce a zero exit");

const architectureAttempts: string[] = [];
const architectureFailures = await runCheckCommands(
	architectureCommands,
	async (command) => {
		architectureAttempts.push(command.args[0]!);
		if (command.args[0] === "test:core-synchronization") throw new Error("native synchronization failed");
	},
	() => {},
);
assertArray(
	architectureAttempts,
	architectureCommands.map((command) => command.args[0]!),
	"A native stress failure must not hide remaining architecture check results",
);
assert(architectureFailures.length === 1 && checkExitCode(architectureFailures) === 1,
	"A failed native check must fail the architecture suite");

for (const status of [130, 143]) {
	const attemptedBeforeInterrupt: string[] = [];
	let caught: unknown;
	try {
		await runCheckCommands(
			releaseCommands.slice(0, 3),
			async (command) => {
				attemptedBeforeInterrupt.push(command.label);
				if (attemptedBeforeInterrupt.length === 2) {
					throw Object.assign(new Error("interrupted"), { status });
				}
			},
			() => {},
		);
	} catch (error) {
		caught = error;
	}
	assert(
		(caught as { status?: unknown })?.status === status,
		`Signal exit ${status} should abort the suite`,
	);
	assert(
		attemptedBeforeInterrupt.length === 2,
		`Signal exit ${status} should prevent later checks from starting`,
	);
}

console.log("Electrobun release check runner passed");
