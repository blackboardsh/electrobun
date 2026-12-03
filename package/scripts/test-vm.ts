import { dirname, join, resolve } from "node:path";
import { mkdtempSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { captureMacosHostResources } from "../../kitchen/scripts/kitchen-hang-diagnostics";
import {
	KITCHEN_MAIN_PROCESSES,
	kitchenVariantKey,
	supportedKitchenMainProcesses,
} from "../../kitchen/scripts/kitchen-matrix-plan";
import {
	resolveHutchBinary,
	runCommandWithSignalForwarding,
	type DevCommand,
} from "./dev";
import { createTestRunDiagnostics } from "./test-run-diagnostics.mjs";

type CreateVmTestCommandsOptions = {
	hutchBinary: string;
	packageDir: string;
	kitchenDir?: string;
	platform?: NodeJS.Platform;
	arch?: string;
	releaseValidation?: boolean;
	excludeCottontail?: boolean;
	macosIntelGraphicsOnly?: boolean;
	macosWindowOnly?: boolean;
	windowsGpuOnly?: boolean;
	windowsSigning?: boolean;
	reportDir?: string;
};

// Every main-process SDK bridges renderer callbacks differently, so each
// backend runs its automated suite against both renderers. CEF delivers
// callbacks on threads/message-pump states the system webview never does (for
// example re-entrant webview-tag creation from a CEF process message), and
// system variants are built without CEF so renderer-neutral tests exercise
// the CEF-to-system fallback.
export const VM_MAIN_PROCESSES = KITCHEN_MAIN_PROCESSES;
export const VM_WEBVIEWS = ["system", "cef"] as const;

// A deadlocked app never exits on its own; fail the stage instead of hanging
// the whole VM run.
export const VM_KITCHEN_TIMEOUT_SECONDS = 1200;
// Focused GPU tests each have a 15–20 second test deadline. Allow cold app
// startup, but preserve time for the other variants if native cleanup hangs.
export const VM_GPU_TIMEOUT_SECONDS = 300;

export function releaseVmCoverage(platform: NodeJS.Platform, arch: string): "full" | "architecture" {
	switch (`${platform}/${arch}`) {
		case "linux/x64":
		case "darwin/arm64":
		case "win32/x64":
			return "full";
		case "linux/arm64":
		case "darwin/x64":
		case "win32/arm64":
			return "architecture";
		default:
			throw new Error(`No release VM coverage policy for ${platform}/${arch}`);
	}
}

// Exact names fail closed through Kitchen's existing single-test selector.
// Each runs in its own process so one GPU failure cannot hide another result.
export const VM_WINDOWS_GPU_TEST_NAMES = [
	"WebGPU adapter: same-size reconfiguration preserves requested texture usage",
	"Three adapter: upstream WebGPURenderer constructor and native frame",
	"Babylon adapter: embedded view renders before and after resize",
	"WebGPU adapter: depth attachment render pass",
] as const;

const displayNames: Record<(typeof VM_MAIN_PROCESSES)[number], string> = {
	cottontail: "Cottontail",
	bun: "Bun",
	zig: "Zig",
	rust: "Rust",
	go: "Go",
	odin: "Odin",
};
const webviewNames: Record<(typeof VM_WEBVIEWS)[number], string> = {
	system: "system webview",
	cef: "CEF",
};

export type VmTestCommand = DevCommand & {
	// Label of an earlier stage whose failure makes this one meaningless (for
	// example, launching variants whose build failed would run stale output).
	requires?: string;
};

export type VmTestFailure = {
	command: VmTestCommand;
	error: unknown;
};

type VmCommandRunner = (command: VmTestCommand) => Promise<void>;
type VmFailureReporter = (failure: VmTestFailure) => void;

export function createVmTestCommands({
	hutchBinary,
	packageDir,
	kitchenDir = join(packageDir, "..", "kitchen"),
	platform = process.platform,
	arch = process.arch,
	releaseValidation = false,
	excludeCottontail = false,
	macosIntelGraphicsOnly = false,
	macosWindowOnly = false,
	windowsGpuOnly = false,
	windowsSigning = process.env.ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING === "1",
	reportDir,
}: CreateVmTestCommandsOptions): VmTestCommand[] {
	if ([releaseValidation, macosIntelGraphicsOnly, macosWindowOnly, windowsGpuOnly].filter(Boolean).length > 1) {
		throw new Error("Release validation cannot be combined with a focused VM diagnostic; select only one mode.");
	}
	const architectureOnly = releaseValidation && releaseVmCoverage(platform, arch) === "architecture";
	const javascriptRuntimes = excludeCottontail ? ["bun"] as const : ["bun", "cottontail"] as const;
	if (windowsGpuOnly && (platform !== "win32" || !["x64", "arm64"].includes(arch))) {
		throw new Error("The focused Windows GPU diagnostic requires native Windows x64 or arm64.");
	}
	if (macosIntelGraphicsOnly && (platform !== "darwin" || arch !== "x64")) {
		throw new Error("The focused Intel graphics diagnostic requires native macOS x64.");
	}
	if (macosWindowOnly) {
		if (platform !== "darwin" || !["x64", "arm64"].includes(arch)) {
			throw new Error("The focused window diagnostic requires native macOS x64 or arm64.");
		}
		const buildLabel = "Build fresh macOS window diagnostic devkit";
		const verifyLabel = "Verify macOS window diagnostic devkit binaries";
		const devkit = join(packageDir, "dist");
		return [{
			label: buildLabel,
			command: hutchBinary,
			// Core-only retains native wrapper/core, launchers, preloads, SDKs,
			// and the devkit manifest; it omits unrelated SDK compiler downloads.
			args: ["build.ts", "--core-only"],
			cwd: packageDir,
		}, {
			label: verifyLabel,
			command: "node",
			args: ["scripts/verify-macho-deployment-target.js", `--arch=${arch}`, devkit],
			cwd: packageDir,
			requires: buildLabel,
		}, ...(["input-os", "display"] as const).flatMap((fixture) =>
			javascriptRuntimes.map((runtime): VmTestCommand => ({
				label: `macOS window ${fixture} diagnostic (${runtime})`,
				command: "node",
				args: [`scripts/test-macos-window-${fixture}.mjs`, `--runtime=${runtime}`],
				cwd: packageDir,
				env: {
					HUTCH_BINARY: hutchBinary,
					HUTCH_ELECTROBUN_DEVKIT_ROOT: devkit,
					...(fixture === "input-os" ? { ELECTROBUN_REQUIRE_OS_INPUT: "1" } : {}),
					...(reportDir ? {
						[fixture === "input-os" ? "ELECTROBUN_WINDOW_INPUT_REPORT" : "ELECTROBUN_WINDOW_DISPLAY_REPORT"]:
							join(reportDir, `${fixture}-${runtime}.json`),
					} : {}),
				},
				// Each runtime and fixture remains independently observable when
				// another fails; none may launch after build/verification failure.
				requires: verifyLabel,
			}))),
		];
	}
	// The build stage builds the package devkit and every Kitchen variant;
	// launch stages reuse both through the same override dev:matrix uses.
	const kitchenEnv = { HUTCH_ELECTROBUN_DEVKIT_ROOT: join(packageDir, "dist") };
	// A release or ordinary full run must not inherit an unrelated diagnostic
	// selector. Native runtimes treat even an empty value as a named selection,
	// so remove these keys from child environments rather than setting them blank.
	// Only the explicit modes below may narrow the existing suite.
	const fullKitchenSelection = {
		AUTO_RUN: "1",
		AUTO_RUN_TEST_NAME: undefined,
		AUTO_RUN_CATEGORY: undefined,
		AUTO_RUN_WGPU: undefined,
		ELECTROBUN_KITCHEN_COVERAGE: "full",
	};
	const variants = macosIntelGraphicsOnly
		? javascriptRuntimes.map((main) => ({ main, webview: "cef" as const }))
		: VM_WEBVIEWS.flatMap((webview) =>
			(windowsGpuOnly ? javascriptRuntimes : supportedKitchenMainProcesses(platform, arch)
				.filter((main) => !excludeCottontail || main !== "cottontail")).map((main) => ({ main, webview })),
		);
	const buildLabel = "Build Electrobun package and Kitchen variants";
	const windowsDevkitVerifyLabel = "Verify Windows GPU diagnostic devkit binaries";
	// On Windows, concurrent Kitchen builds deadlock: Go's cgo shells out to
	// `zig cc` and the Rust variants likewise vendor `zig` for their C
	// dependencies, so multiple variants race on Zig's shared global cache
	// and freeze `link.exe`. Build variants serially there; other hosts keep
	// the default parallelism.
	const buildArgs = [
		"dev:matrix",
		"--build-only",
		`--with=${variants.map(({ main, webview }) => `${main}:${webview}`).join(",")}`,
		...(platform === "win32" || macosIntelGraphicsOnly ? ["--jobs=1"] : []),
	];
	const kitchenCommands: VmTestCommand[] = [
		{
			label: buildLabel,
			command: hutchBinary,
			args: buildArgs,
			cwd: packageDir,
		},
		...(windowsGpuOnly ? [{
			label: windowsDevkitVerifyLabel,
			command: "node",
			args: ["scripts/verify-windows-binary-architecture.mjs", `--arch=${arch}`, kitchenEnv.HUTCH_ELECTROBUN_DEVKIT_ROOT],
			cwd: packageDir,
			requires: buildLabel,
		}] : []),
		// Launch one at a time: concurrent apps contend for focus, the CEF
		// remote-debugging port, and window-manager state that tests assert.
		...variants.flatMap(({ main, webview }): VmTestCommand[] => {
			const variantName = `${displayNames[main]} + ${webviewNames[webview]}`;
			const verifyLabel = `Verify Kitchen ${windowsGpuOnly ? "Windows" : "macOS"} binaries (${variantName})`;
			const variantKey = kitchenVariantKey({
				mainProcess: main,
				renderer: webview === "system" ? "native" : "cef",
			});
			const verification: VmTestCommand[] = platform === "darwin" || windowsGpuOnly ? [{
				// Inspect the packaged executables and bundled libraries, including
				// native architecture and macOS minimum deployment targets.
				label: verifyLabel,
				command: "node",
				args: [
					windowsGpuOnly ? "scripts/verify-windows-binary-architecture.mjs" : "scripts/verify-macho-deployment-target.js",
					`--arch=${arch}`,
					join(kitchenDir, "build", "matrix", variantKey),
				],
				cwd: packageDir,
				requires: windowsGpuOnly ? windowsDevkitVerifyLabel : buildLabel,
			}] : [];
			if (windowsGpuOnly) return [...verification, ...VM_WINDOWS_GPU_TEST_NAMES.map((name): VmTestCommand => ({
				label: `Windows GPU diagnostic (${variantName}): ${name}`,
				command: hutchBinary,
				args: ["scripts/kitchen-matrix.ts", "--launch-only", `--with=${main}:${webview}`, `--timeout=${VM_GPU_TIMEOUT_SECONDS}`],
				cwd: kitchenDir,
				env: {
					...kitchenEnv,
					...fullKitchenSelection,
					AUTO_RUN: undefined,
					AUTO_RUN_CATEGORY: undefined,
					AUTO_RUN_WGPU: undefined,
					AUTO_RUN_TEST_NAME: name,
				},
				requires: verifyLabel,
			}))];
			return [...verification, {
				label: `Kitchen ${macosIntelGraphicsOnly ? "Babylon diagnostic" : architectureOnly && main === "bun" ? "architecture tests" : "automated tests"} (${variantName})`,
				command: hutchBinary,
				args: [
					"scripts/kitchen-matrix.ts",
					"--launch-only",
					`--with=${main}:${webview}`,
					`--timeout=${VM_KITCHEN_TIMEOUT_SECONDS}`,
				],
				cwd: kitchenDir,
				env: {
					...kitchenEnv,
					...fullKitchenSelection,
					...(macosIntelGraphicsOnly ? {
						// Run both Babylon tests using the real app and CEF. Clear
						// inherited selectors so they cannot launch a second suite.
						AUTO_RUN: undefined,
						AUTO_RUN_TEST_NAME: undefined,
						AUTO_RUN_WGPU: undefined,
						AUTO_RUN_CATEGORY: "Babylon",
					} : architectureOnly && main === "bun" ? {
						ELECTROBUN_KITCHEN_COVERAGE: "architecture",
					} : {}),
					// Preserve AppKit transition evidence in the normal VM job.
					...(platform === "darwin" ? { ELECTROBUN_DEBUG_FULLSCREEN: "1" } : {}),
				},
				requires: platform === "darwin" ? verifyLabel : buildLabel,
			}];
		}),
	];
	if (macosIntelGraphicsOnly || windowsGpuOnly) return kitchenCommands;
	return [
		...kitchenCommands,
		{
			// Includes the desktop-only native tests (dialogs, DPI, X11 geometry,
			// Wayland capture, views URLs, WebView2, Windows UI) that need a real
			// session; they skip themselves on other platforms.
			label: architectureOnly ? "Native unit and platform fixtures" : "Unit and native tests",
			command: hutchBinary,
			args: [architectureOnly ? "test:unit-native" : "test:unit"],
			cwd: packageDir,
		},
		...(!architectureOnly ? [{
			label: "Kitchen tooling tests",
			command: hutchBinary,
			args: ["test:tooling"],
			cwd: kitchenDir,
		}] : []),
		{
			label: "Shared updater and SDK tests",
			command: hutchBinary,
			args: ["test:updater-unit"],
			cwd: packageDir,
		},
		{
			label: "Full install/update/uninstall lifecycle",
			command: hutchBinary,
			args: ["test:updater-lifecycle"],
			cwd: packageDir,
			env: {
				ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING: platform === "win32" && windowsSigning ? "1" : "0",
				ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS: "0",
			},
		},
		{
			label: architectureOnly && platform === "win32"
				? `Zig ${windowsSigning ? "signed headless " : ""}install/start/uninstall smoke`
				: "Zig install/update/uninstall lifecycle",
			command: hutchBinary,
			args: [architectureOnly && platform === "win32"
				? "test:updater-lifecycle:zig-install-uninstall" : "test:updater-lifecycle:zig"],
			cwd: packageDir,
			// Reuse the Zig lifecycle for signed headless install coverage. Bun
			// retains the ordinary Setup path without another set of builds.
			env: {
				ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING: platform === "win32" && windowsSigning ? "1" : "0",
				ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS: platform === "win32" && windowsSigning ? "1" : "0",
			},
		},
		{
			label: "Native updater tests",
			command: join(packageDir, "vendors", "zig", platform === "win32" ? "zig.exe" : "zig"),
			args: ["build", "test"],
			cwd: join(packageDir, "src", "extractor"),
		},
		...(platform === "win32" ? [{
			label: "Windows uninstaller command diagnostics",
			command: "node",
			args: ["scripts/test-windows-uninstaller.mjs"],
			cwd: packageDir,
			env: { ELECTROBUN_WINDOWS_FOCUS: "command-diagnostics" },
		}] : []),
		{
			label: "Release checks",
			command: hutchBinary,
			args: releaseValidation
				? ["scripts/check-release.ts", architectureOnly ? "architecture" : "release-vm"]
				: ["check:release"],
			cwd: packageDir,
		},
		{
			label: "Native-only WebView RPC integration",
			command: hutchBinary,
			args: ["test:native-rpc"],
			cwd: packageDir,
			env: { ...kitchenEnv, ...(excludeCottontail ? { ELECTROBUN_NATIVE_RPC_MAINS: "bun" } : {}) },
			requires: buildLabel,
		},
		...javascriptRuntimes.map((mainProcess) => ({
			label: `Hosted web app template navigation and persistence (${mainProcess})`,
			command: hutchBinary,
			args: ["test:remote-web-app-template"],
			cwd: packageDir,
			env: { ...kitchenEnv, ELECTROBUN_REMOTE_TEMPLATE_MAIN: mainProcess },
			requires: buildLabel,
		})),
		...(platform === "linux" ? [{
			label: "Linux hidden-progress installer",
			command: hutchBinary,
			args: ["test:linux-hidden-installer"],
			cwd: packageDir,
		}] : []),
		...(platform === "darwin" ? [{
			label: "macOS packaged window input through OS events",
			command: excludeCottontail ? "node" : hutchBinary,
			args: excludeCottontail ? ["scripts/test-macos-window-input-os.mjs", "--runtime=bun"] : ["test:macos-window-input-os"],
			cwd: packageDir,
			env: kitchenEnv,
			requires: buildLabel,
		}, {
			label: "macOS packaged mixed-scale display transitions",
			command: excludeCottontail ? "node" : hutchBinary,
			args: excludeCottontail ? ["scripts/test-macos-window-display.mjs", "--runtime=bun"] : ["test:macos-window-display"],
			cwd: packageDir,
			env: kitchenEnv,
			requires: buildLabel,
		}, {
			label: "macOS CEF partition persistence across process restarts",
			command: hutchBinary,
			args: ["test:macos-cef-persistence"],
			cwd: packageDir,
			env: kitchenEnv,
			requires: buildLabel,
		}, ...(!excludeCottontail ? [{
			label: "macOS runtime startup and watch memory regressions",
			command: hutchBinary,
			args: ["test:macos-runtime-regressions"],
			cwd: packageDir,
			env: kitchenEnv,
			requires: buildLabel,
		}] : []), {
			label: "macOS expanded bundle and uninstaller regressions",
			command: hutchBinary,
			args: ["test:macos-uninstaller"],
			cwd: packageDir,
		}, {
			label: "macOS signed expanded bundle full and delta update lifecycle",
			command: hutchBinary,
			args: ["test:macos-expanded-lifecycle"],
			cwd: packageDir,
			env: kitchenEnv,
			requires: buildLabel,
		}, ...(!excludeCottontail ? [{
			label: "macOS signed expanded Cottontail full and delta update lifecycle",
			command: hutchBinary,
			args: ["test:macos-expanded-cottontail-lifecycle"],
			cwd: packageDir,
			env: kitchenEnv,
			requires: buildLabel,
		}] : [])] : []),
	];
}

export function parseVmTestArgs(args: string[]): { releaseValidation: boolean; macosIntelGraphicsOnly: boolean; macosWindowOnly: boolean; windowsGpuOnly: boolean } {
	for (const arg of args) {
		if (arg !== "--release-validation" && arg !== "--macos-intel-graphics-only" && arg !== "--macos-window-only" && arg !== "--windows-gpu-only") {
			throw new Error(`Unknown VM test argument: ${arg}`);
		}
	}
	const selection = {
		releaseValidation: args.includes("--release-validation"),
		macosIntelGraphicsOnly: args.includes("--macos-intel-graphics-only"),
		macosWindowOnly: args.includes("--macos-window-only"),
		windowsGpuOnly: args.includes("--windows-gpu-only"),
	};
	if (Object.values(selection).filter(Boolean).length > 1) {
		throw new Error("Release validation cannot be combined with a focused VM diagnostic; select only one mode.");
	}
	return selection;
}

export function validateWindowDiagnosticReport(command: VmTestCommand): void {
	const inputReport = command.env?.ELECTROBUN_WINDOW_INPUT_REPORT;
	const displayReport = command.env?.ELECTROBUN_WINDOW_DISPLAY_REPORT;
	const path = inputReport ?? displayReport;
	if (!path) return;
	const report = JSON.parse(readFileSync(path, "utf8"));
	if (inputReport ? report.passed !== true : report.status !== "passed") {
		throw new Error(`${command.label} did not validate the requested desktop behavior: ${report.skipReason ?? report.error ?? report.status ?? "no passing result"}. Report: ${path}`);
	}
}

function errorStatus(error: unknown): number | null {
	const status = (error as { status?: unknown })?.status;
	return typeof status === "number" && Number.isInteger(status) ? status : null;
}

function defaultFailureReporter(failure: VmTestFailure): void {
	const detail =
		failure.error instanceof Error
			? failure.error.message
			: String(failure.error);
	console.error(
		`[test:vm] ${failure.command.label} failed; continuing with the remaining stages.\n${detail}`,
	);
}

export async function runVmTestCommands(
	commands: VmTestCommand[],
	runCommand: VmCommandRunner = runCommandWithSignalForwarding,
	reportFailure: VmFailureReporter = defaultFailureReporter,
): Promise<VmTestFailure[]> {
	const failures: VmTestFailure[] = [];
	for (const command of commands) {
		if (
			command.requires &&
			failures.some((failure) => failure.command.label === command.requires)
		) {
			const failure = {
				command,
				error: new Error(`Skipped because "${command.requires}" failed.`),
			};
			failures.push(failure);
			reportFailure(failure);
			continue;
		}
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

async function main(): Promise<void> {
	const packageDir = resolve(import.meta.dirname, "..");
	const hutchBinary = resolveHutchBinary(packageDir);
	const selection = parseVmTestArgs(process.argv.slice(2));
	const reportDir = selection.macosWindowOnly
		? mkdtempSync(join(process.env.ELECTROBUN_DIAGNOSTICS_TEMP || tmpdir(), "electrobun-window-diagnostic-"))
		: undefined;
	const excludeCottontail = process.env.ELECTROBUN_CI_EXCLUDE_COTTONTAIL === "1";
	const commands = createVmTestCommands({ hutchBinary, packageDir, ...selection, excludeCottontail, reportDir });
	if (selection.releaseValidation) {
		console.log(`[test:vm] Release coverage: ${releaseVmCoverage(process.platform, process.arch)} (${process.platform}/${process.arch})`);
	}
	const diagnostics = createTestRunDiagnostics("test-vm", commands);
	console.log(`[test:vm] Logs and runtime details: ${diagnostics.summaryPath}`);
	if (reportDir) console.log(`[test:vm] Window fixture reports: ${reportDir}`);
	let failures: VmTestFailure[];
	try {
		failures = await runVmTestCommands(commands,
			async (command) => {
				await diagnostics.run(command, async (stage: VmTestCommand, options: Parameters<typeof runCommandWithSignalForwarding>[1]) => {
					await runCommandWithSignalForwarding(stage, options);
					// Focused window runs must exercise real input/display behavior;
					// a capability skip remains visible in its report and fails this
					// diagnostic instead of being counted as a successful test.
					validateWindowDiagnosticReport(stage);
				});
				if (command === commands[0]) {
					try {
						await captureMacosHostResources({
							reportPath: join(dirname(diagnostics.summaryPath), "host-after-preparation.json"),
						});
					} catch (error) {
						console.error(`[test:vm] Could not write host resource diagnostics: ${error}`);
					}
				}
			},
			(failure) => {
				diagnostics.recordFailure(failure);
				defaultFailureReporter(failure);
			},
		);
		diagnostics.finish(failures);
	} catch (error) {
		diagnostics.finish([], error);
		console.error(`[test:vm] Logs and runtime details: ${diagnostics.summaryPath}`);
		throw error;
	}

	if (failures.length === 0) {
		console.log("[test:vm] All VM test stages passed.");
		return;
	}

	console.error(
		`[test:vm] ${failures.length} of ${commands.length} stages failed:\n${failures
			.map((failure) => `  - ${failure.command.label}`)
			.join("\n")}\n[test:vm] Logs and runtime details: ${diagnostics.summaryPath}`,
	);
	process.exitCode = 1;
}

if (import.meta.main) {
	main().catch((error) => {
		console.error(error instanceof Error ? error.message : String(error));
		process.exitCode = errorStatus(error) ?? 1;
	});
}
