import { dirname, join, resolve } from "node:path";
import { existsSync, mkdtempSync, readFileSync } from "node:fs";
import { availableParallelism, tmpdir } from "node:os";
import { captureMacosHostResources } from "../../kitchen/scripts/kitchen-hang-diagnostics";
import {
	KITCHEN_MAIN_PROCESSES,
	kitchenVariantKey,
	supportedKitchenMainProcesses,
} from "../../kitchen/scripts/kitchen-matrix-plan";
import {
	resolveHutchBinary,
	runCommandWithSignalForwarding,
	windowsTaskkill,
	type DevCommand,
} from "./dev";
import { createTestRunDiagnostics } from "./test-run-diagnostics.mjs";
import { createMatrixDevCommands } from "./dev-matrix";
import { createReleaseCheckCommands } from "./check-release";

type CreateVmTestCommandsOptions = {
	hutchBinary: string;
	packageDir: string;
	kitchenDir?: string;
	platform?: NodeJS.Platform;
	arch?: string;
	releaseValidation?: boolean;
	callbackTestsInBuild?: boolean;
	architectureOnly?: boolean;
	reuseDevkit?: boolean;
	excludeCottontail?: boolean;
	cottontailOnly?: boolean;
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

type WindowsPair = { lifecycle: VmTestCommand; stress: VmTestCommand };

// Full Core stress owns its own scratch directory and child
// watchdogs. Run it beside a single app fixture on large x64 workers.
// The installer fixtures still serialize all desktop and signing operations.
export function planWindowsVmOverlap(commands: VmTestCommand[], {
	enabled, releaseValidation, platform, arch, cpus, canStopTree,
}: {
	enabled: boolean; releaseValidation: boolean; platform: string;
	arch: string; cpus: number; canStopTree: boolean;
}): { commands: VmTestCommand[]; pair?: WindowsPair } {
	if (!enabled || !releaseValidation || platform !== "win32" || arch !== "x64" ||
		!Number.isInteger(cpus) || cpus < 8 || !canStopTree) return { commands };

	const release = commands.find(command => command.args[0] === "scripts/check-release.ts" &&
		command.args[1] === "release-vm");
	const lifecycle = commands.find(command => command.args[0] === "scripts/test-updater-lifecycle.mjs" &&
		command.args[1] === "--backend=bun");
	if (!release || !lifecycle?.requires || commands.indexOf(release) <= commands.indexOf(lifecycle)) {
		throw new Error("Windows overlap requires the full release VM plan");
	}
	// Expand the existing catalog directly into the VM report, so every
	// check keeps independent logs and timings. There is no skip mode.
	const checks = createReleaseCheckCommands({
		hutchBinary: release.command, packageDir: release.cwd, suite: "release-vm",
	});
	const stress = checks.filter(check => check.args[0] === "test:core-synchronization");
	if (stress.length !== 1) throw new Error("Expected one full Core synchronization check");
	return {
		commands: commands.flatMap(command => command === release ? checks : [command]),
		pair: { lifecycle, stress: stress[0]! },
	};
}

function linuxCefLifecycle(packageDir: string, kitchenDir: string, requires: string): VmTestCommand {
	return {
		label: "Linux CEF child removal and browser shutdown",
		command: "node",
		args: ["scripts/test-linux-cef-lifecycle.mjs", kitchenDir],
		cwd: packageDir,
		requires,
	};
}

// Secondary release targets validate their shipped ABI and known architecture
// regressions. Reuse the devkit produced by this job: rebuilding a Debug devkit
// and running whole OS behavioral suites belongs to the primary VM jobs.
export function createArchitectureTestCommands({
	hutchBinary, packageDir, kitchenDir = join(packageDir, "..", "kitchen"),
	platform = process.platform, arch = process.arch,
	windowsSigning = process.env.ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING === "1",
}: CreateVmTestCommandsOptions): VmTestCommand[] {
	if (releaseVmCoverage(platform, arch) !== "architecture") {
		throw new Error(`Focused architecture coverage is only for secondary targets: ${platform}/${arch}`);
	}
	const devkit = join(packageDir, "dist");
	const environment = { HUTCH_ELECTROBUN_DEVKIT_ROOT: devkit, HUTCH_BINARY: hutchBinary };
	const verifyLabel = "Verify reused release devkit identity and native binaries";
	const gpuBuildLabel = "Build two Bun GPU fixtures against release devkit";
	const gpuTest = "WebGPU adapter: same-size reconfiguration preserves requested texture usage";
	return [{
		label: verifyLabel, command: "node",
		args: ["scripts/verify-architecture-devkit.mjs"], cwd: packageDir,
	}, {
		label: "Bun FFI string arguments and callback ownership",
		command: "node", args: ["scripts/run-bun-test.js", "src/sdks/main/proc/ffiCString.test.ts"],
		cwd: packageDir, env: environment, requires: verifyLabel,
	}, {
		label: "Bun native and CEF startup, RPC and shutdown",
		command: "node", args: ["scripts/test-native-rpc.mjs"], cwd: packageDir,
		env: { ...environment, ELECTROBUN_NATIVE_RPC_MAINS: "bun,bun-aot", ELECTROBUN_NATIVE_RPC_RENDERERS: "native,cef" },
		requires: verifyLabel,
	}, {
		label: "Native SDK architecture and callback boundaries",
		command: "node", args: ["scripts/test-native-sdk-architecture.mjs", "--devkit", devkit],
		cwd: packageDir, env: environment, requires: verifyLabel,
	}, {
		label: gpuBuildLabel, command: hutchBinary,
		args: ["scripts/kitchen-matrix.ts", "--build-only", "--with=bun:system,bun:cef", "--jobs=1"],
		cwd: kitchenDir, env: environment, requires: verifyLabel,
	}, ...VM_WEBVIEWS.flatMap((webview): VmTestCommand[] => {
		const auditLabel = `Verify Bun ${webview} GPU fixture binaries`;
		const variantKey = kitchenVariantKey({ mainProcess: "bun", renderer: webview === "system" ? "native" : "cef" });
		return [{
			label: auditLabel, command: "node",
			args: ["scripts/verify-architecture-devkit.mjs", "--binaries-only", join(kitchenDir, "build", "matrix", variantKey)],
			cwd: packageDir, requires: gpuBuildLabel,
		}, {
		label: `Native GPU surface readback (${webview})`, command: hutchBinary,
		args: ["scripts/kitchen-matrix.ts", "--launch-only", `--with=bun:${webview}`, `--timeout=${VM_GPU_TIMEOUT_SECONDS}`],
		cwd: kitchenDir, requires: auditLabel,
		env: {
			...environment, AUTO_RUN: undefined, AUTO_RUN_TEST_NAME: gpuTest,
			AUTO_RUN_CATEGORY: undefined, AUTO_RUN_WGPU: undefined,
			ELECTROBUN_KITCHEN_COVERAGE: "full",
		},
		}, ...(platform === "linux" && webview === "cef"
			? [linuxCefLifecycle(packageDir, kitchenDir, auditLabel)] : [])];
	}), {
		label: "Native queue and callback synchronization regressions",
		command: "node", args: ["scripts/core-synchronization-stress.mjs", "--architecture"],
		cwd: packageDir, env: environment, requires: verifyLabel,
	}, ...(platform === "win32" ? [{
		label: "Windows ARM Threaded shutdown regression",
		command: "node", args: ["scripts/test-windows-threaded-shutdown.mjs"],
		cwd: packageDir, env: environment, requires: verifyLabel,
	}] : []), {
		label: `Zig ${platform === "win32" && windowsSigning ? "signed headless " : ""}install/start/uninstall smoke`,
		command: "node", args: ["scripts/test-updater-lifecycle.mjs", "--backend=zig", "--focus=install-uninstall",
			...(platform === "darwin" ? ["--macos-expanded"] : [])],
		cwd: packageDir, requires: verifyLabel,
		env: {
			...environment,
			ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING: platform === "win32" && windowsSigning ? "1" : "0",
			ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS: platform === "win32" && windowsSigning ? "1" : "0",
		},
	}, ...(platform === "win32" ? [{
		// Run the same real app/helper update regressions as the primary Windows
		// VM suite, using this ARM64 release's verified Core and extractor.
		label: "Windows ARM Bun update lifecycle regressions",
		command: "node", args: ["scripts/test-updater-lifecycle.mjs", "--backend=bun", "--focus=update"],
		cwd: packageDir, requires: verifyLabel,
		env: {
			...environment,
			ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING: windowsSigning ? "1" : "0",
			ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS: "0",
		},
	}] : [])];
}

export function createVmTestCommands({
	hutchBinary,
	packageDir,
	kitchenDir = join(packageDir, "..", "kitchen"),
	platform = process.platform,
	arch = process.arch,
	releaseValidation = false,
	callbackTestsInBuild = false,
	architectureOnly: explicitArchitecture = false,
	reuseDevkit = false,
	excludeCottontail = false,
	cottontailOnly = false,
	macosIntelGraphicsOnly = false,
	macosWindowOnly = false,
	windowsGpuOnly = false,
	windowsSigning = process.env.ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING === "1",
	reportDir,
}: CreateVmTestCommandsOptions): VmTestCommand[] {
	if ([releaseValidation, explicitArchitecture, macosIntelGraphicsOnly, macosWindowOnly, windowsGpuOnly, cottontailOnly].filter(Boolean).length > 1) {
		throw new Error("Select only one release or focused VM diagnostic mode.");
	}
	if (releaseValidation) releaseVmCoverage(platform, arch); // Reject undeclared release targets.
	if (explicitArchitecture) {
		if (!reuseDevkit) throw new Error("Secondary architecture checks require --reuse-devkit in the release build job.");
		return createArchitectureTestCommands({ hutchBinary, packageDir, kitchenDir, platform, arch, windowsSigning });
	}
	if (reuseDevkit && !cottontailOnly) throw new Error("--reuse-devkit requires --architecture-only or --cottontail-only.");
	if (cottontailOnly) {
		if (excludeCottontail) throw new Error("--cottontail-only cannot run with ELECTROBUN_CI_EXCLUDE_COTTONTAIL=1.");
		releaseVmCoverage(platform, arch); // Restrict the diagnostic to known desktop targets.
		if (!supportedKitchenMainProcesses(platform, arch).includes("cottontail")) {
			throw new Error(`Cottontail is unsupported on ${platform}/${arch}.`);
		}
	}
	const javascriptRuntimes = cottontailOnly ? ["cottontail"] as const
		: excludeCottontail ? ["bun"] as const : ["bun", "cottontail"] as const;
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
	const kitchenEnv = {
		HUTCH_ELECTROBUN_DEVKIT_ROOT: join(packageDir, "dist"),
		...(cottontailOnly ? { HUTCH_BINARY: hutchBinary } : {}),
	};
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
	const selectedMains = cottontailOnly || windowsGpuOnly ? javascriptRuntimes
		: supportedKitchenMainProcesses(platform, arch).filter((main) => !excludeCottontail || main !== "cottontail");
	const variants = macosIntelGraphicsOnly
		? javascriptRuntimes.map((main) => ({ main, webview: "cef" as const }))
		: VM_WEBVIEWS.flatMap((webview) => selectedMains.map((main) => ({ main, webview })));
	const buildLabel = cottontailOnly ? "Build Cottontail Kitchen variants" : "Build Electrobun package and Kitchen variants";
	const windowsDevkitVerifyLabel = "Verify Windows GPU diagnostic devkit binaries";
	// On Windows, concurrent Kitchen builds deadlock: Go's cgo shells out to
	// `zig cc` and the Rust variants likewise vendor `zig` for their C
	// dependencies, so multiple variants race on Zig's shared global cache
	// and freeze `link.exe`. Build variants serially there; other hosts keep
	// the default parallelism.
	const matrixArgs = [
		"--build-only",
		`--with=${variants.map(({ main, webview }) => `${main}:${webview}`).join(",")}`,
		...(platform === "win32" || macosIntelGraphicsOnly || cottontailOnly ? ["--jobs=1"] : []),
	];
	const prepare: VmTestCommand[] = [];
	const verifiedCottontailDevkit = "Verify Cottontail devkit identity and native binaries";
	if (cottontailOnly) {
		// Only the JavaScript SDK is needed. Reuse still verifies the requested
		// checkout's dist and always builds both Kitchen apps from current sources.
		const fresh = "Build fresh Cottontail devkit";
		if (!reuseDevkit) prepare.push({
			label: fresh, command: hutchBinary, args: ["build.ts", "--core-only"], cwd: packageDir,
		});
		prepare.push({
			label: verifiedCottontailDevkit, command: "node",
			args: ["scripts/verify-architecture-devkit.mjs"], cwd: packageDir,
			...(!reuseDevkit ? { requires: fresh } : {}),
		});
		const steps = createMatrixDevCommands({ hutchBinary, packageDir, kitchenDir, platform, matrixArgs, skipPackageBuild: true });
		for (const step of steps) prepare.push({
			...step, requires: prepare.at(-1)!.label,
			...(step === steps.at(-1) ? { label: buildLabel, env: kitchenEnv } : {}),
		});
	} else {
		prepare.push({ label: buildLabel, command: hutchBinary, args: ["dev:matrix", ...matrixArgs], cwd: packageDir });
	}
	const kitchenCommands: VmTestCommand[] = [
		...prepare,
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
				label: `Kitchen ${macosIntelGraphicsOnly ? "Babylon diagnostic" : "automated tests"} (${variantName})`,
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
					} : {}),
					// Preserve AppKit transition evidence in the normal VM job.
					...(platform === "darwin" ? { ELECTROBUN_DEBUG_FULLSCREEN: "1" } : {}),
				},
				requires: platform === "darwin" ? verifyLabel : buildLabel,
			}];
		}),
	];
	if (cottontailOnly) return [
		...kitchenCommands,
		// Keep renderer failures independent of each other and of Kitchen.
		...(["native", "cef"] as const).map((renderer): VmTestCommand => ({
			label: `Cottontail WebView RPC (${renderer})`,
			command: "node", args: ["scripts/test-native-rpc.mjs"], cwd: packageDir,
			requires: verifiedCottontailDevkit,
			env: { ...kitchenEnv, ELECTROBUN_NATIVE_RPC_MAINS: "cottontail", ELECTROBUN_NATIVE_RPC_RENDERERS: renderer },
		})),
	];
	if (macosIntelGraphicsOnly || windowsGpuOnly) return kitchenCommands;
	// build:release replaces the Kitchen devkit in dist. All subsequent dist
	// consumers depend on the verified replacement, even if Kitchen failed.
	const releaseBuildLabel = "Build shared release devkit";
	const releaseVerifyLabel = "Verify shared release devkit identity and native binaries";
	const lifecycleEnv = { ...kitchenEnv, HUTCH_BINARY: hutchBinary };
	return [
		...kitchenCommands,
		// Check the shutdown barrier in a fresh process while the already-built
		// Bun + CEF Kitchen fixture is still available.
		...(platform === "linux" ? [linuxCefLifecycle(packageDir, kitchenDir, buildLabel)] : []),
		{
			// Includes the desktop-only native tests (dialogs, DPI, X11 geometry,
			// Wayland capture, views URLs, WebView2, Windows UI) that need a real
			// session; they skip themselves on other platforms.
			label: "Unit and native tests",
			command: hutchBinary,
			args: ["test:unit"],
			cwd: packageDir,
		},
		{
			label: "Kitchen tooling tests",
			command: hutchBinary,
			args: [releaseValidation && callbackTestsInBuild ? "test:tooling:release-vm" : "test:tooling"],
			cwd: kitchenDir,
		},
		{
			label: "Shared updater and SDK tests",
			command: hutchBinary,
			args: ["test:updater-unit"],
			cwd: packageDir,
		},
		{
			label: releaseBuildLabel,
			command: hutchBinary,
			args: ["build:release"],
			cwd: packageDir,
		},
		{
			label: releaseVerifyLabel,
			command: "node",
			args: ["scripts/verify-architecture-devkit.mjs"],
			cwd: packageDir,
			requires: releaseBuildLabel,
		},
		{
			label: "Full install/update/uninstall lifecycle",
			command: "node",
			args: ["scripts/test-updater-lifecycle.mjs", "--backend=bun"],
			cwd: packageDir,
			requires: releaseVerifyLabel,
			env: {
				...lifecycleEnv,
				ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING: platform === "win32" && windowsSigning ? "1" : "0",
				ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS: "0",
			},
		},
		{
			label: "Zig install/update/uninstall lifecycle",
			command: "node",
			args: ["scripts/test-updater-lifecycle.mjs", "--backend=zig"],
			cwd: packageDir,
			requires: releaseVerifyLabel,
			// Reuse the Zig lifecycle for signed headless install coverage. Bun
			// retains the ordinary Setup path without another set of builds.
			env: {
				...lifecycleEnv,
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
				? ["scripts/check-release.ts", "release-vm"]
				: ["check:release"],
			cwd: packageDir,
		},
		{
			label: "Native-only WebView RPC integration",
			command: hutchBinary,
			args: ["test:native-rpc"],
			cwd: packageDir,
			env: { ...kitchenEnv, ...(excludeCottontail ? { ELECTROBUN_NATIVE_RPC_MAINS: "bun,bun-aot" } : {}) },
			requires: releaseVerifyLabel,
		},
		...javascriptRuntimes.map((mainProcess) => ({
			label: `Hosted web app template navigation and persistence (${mainProcess})`,
			command: hutchBinary,
			args: ["test:remote-web-app-template"],
			cwd: packageDir,
			env: { ...kitchenEnv, ELECTROBUN_REMOTE_TEMPLATE_MAIN: mainProcess },
			requires: releaseVerifyLabel,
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
			requires: releaseVerifyLabel,
		}, {
			label: "macOS packaged mixed-scale display transitions",
			command: excludeCottontail ? "node" : hutchBinary,
			args: excludeCottontail ? ["scripts/test-macos-window-display.mjs", "--runtime=bun"] : ["test:macos-window-display"],
			cwd: packageDir,
			env: kitchenEnv,
			requires: releaseVerifyLabel,
		}, {
			label: "macOS CEF partition persistence across process restarts",
			command: hutchBinary,
			args: ["test:macos-cef-persistence"],
			cwd: packageDir,
			env: kitchenEnv,
			requires: releaseVerifyLabel,
		}, {
			label: "macOS WebView focus transfers",
			command: "node",
			args: ["scripts/test-macos-webview-focus.mjs"],
			cwd: packageDir,
			env: kitchenEnv,
			requires: releaseVerifyLabel,
		}, ...(!excludeCottontail ? [{
			label: "macOS runtime startup and watch memory regressions",
			command: hutchBinary,
			args: ["test:macos-runtime-regressions"],
			cwd: packageDir,
			env: kitchenEnv,
			requires: releaseVerifyLabel,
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
			requires: releaseVerifyLabel,
		}, ...(!excludeCottontail ? [{
			label: "macOS signed expanded Cottontail full and delta update lifecycle",
			command: hutchBinary,
			args: ["test:macos-expanded-cottontail-lifecycle"],
			cwd: packageDir,
			env: kitchenEnv,
			requires: releaseVerifyLabel,
		}] : [])] : []),
	];
}

export function parseVmTestArgs(args: string[]): {
	releaseValidation: boolean; architectureOnly: boolean; reuseDevkit: boolean;
	macosIntelGraphicsOnly: boolean; macosWindowOnly: boolean; windowsGpuOnly: boolean; cottontailOnly: boolean;
} {
	for (const arg of args) {
		if (!["--release-validation", "--architecture-only", "--reuse-devkit", "--macos-intel-graphics-only", "--macos-window-only", "--windows-gpu-only", "--cottontail-only"].includes(arg)) {
			throw new Error(`Unknown VM test argument: ${arg}`);
		}
	}
	const selection = {
		releaseValidation: args.includes("--release-validation"),
		architectureOnly: args.includes("--architecture-only"),
		reuseDevkit: args.includes("--reuse-devkit"),
		macosIntelGraphicsOnly: args.includes("--macos-intel-graphics-only"),
		macosWindowOnly: args.includes("--macos-window-only"),
		windowsGpuOnly: args.includes("--windows-gpu-only"),
		cottontailOnly: args.includes("--cottontail-only"),
	};
	if ([selection.releaseValidation, selection.architectureOnly, selection.macosIntelGraphicsOnly,
		selection.macosWindowOnly, selection.windowsGpuOnly, selection.cottontailOnly].filter(Boolean).length > 1) {
		throw new Error("Select only one release or focused VM diagnostic mode.");
	}
	if (selection.architectureOnly && !selection.reuseDevkit) {
		throw new Error("--architecture-only requires --reuse-devkit from the release build job.");
	}
	if (selection.reuseDevkit && !selection.architectureOnly && !selection.cottontailOnly) {
		throw new Error("--reuse-devkit requires --architecture-only or --cottontail-only.");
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
	pair?: WindowsPair,
): Promise<VmTestFailure[]> {
	const failures: VmTestFailure[] = [];
	const blocked = (command: VmTestCommand) => command.requires &&
		failures.some(failure => failure.command.label === command.requires);
	const run = async (command: VmTestCommand) => {
		if (blocked(command)) {
			const failure = {
				command,
				error: new Error(`Skipped because "${command.requires}" failed.`),
			};
			failures.push(failure);
			reportFailure(failure);
			return;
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
	};
	let stressRan = false;
	for (const command of commands) {
		if (pair && command === pair.lifecycle && !blocked(command)) {
			// Settle both streams even on interruption, before finalizing
			// the report or starting the next lifecycle.
			const results = await Promise.allSettled([run(command), run(pair.stress)]);
			for (const result of results) if (result.status === "rejected") throw result.reason;
			stressRan = true;
		} else if (!stressRan || command !== pair?.stress) {
			// A failed devkit verification skips the lifecycle, but the
			// independent stress suite must still run in its normal slot.
			await run(command);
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
	const plan = createVmTestCommands({
		hutchBinary, packageDir, ...selection, excludeCottontail, reportDir,
		callbackTestsInBuild: process.env.ELECTROBUN_CALLBACK_TESTS_IN_BUILD === "1",
	});
	const { commands, pair } = planWindowsVmOverlap(plan, {
		enabled: process.env.ELECTROBUN_WINDOWS_VM_OVERLAP === "1",
		releaseValidation: selection.releaseValidation,
		platform: process.platform, arch: process.arch, cpus: availableParallelism(),
		canStopTree: process.platform === "win32" && existsSync(windowsTaskkill),
	});
	if (pair) console.log("[test:vm] Running full Core stress alongside the Windows Bun lifecycle");
	if (selection.releaseValidation || selection.architectureOnly) {
		console.log(`[test:vm] Release coverage: ${selection.architectureOnly ? "architecture" : "full"} (${process.platform}/${process.arch})`);
	}
	const diagnostics = createTestRunDiagnostics("test-vm", commands);
	console.log(`[test:vm] Logs and runtime details: ${diagnostics.summaryPath}`);
	if (reportDir) console.log(`[test:vm] Window fixture reports: ${reportDir}`);
	let failures: VmTestFailure[];
	try {
		failures = await runVmTestCommands(commands,
			async (command) => {
				await diagnostics.run(command, async (stage: VmTestCommand, options: Parameters<typeof runCommandWithSignalForwarding>[1]) => {
					await runCommandWithSignalForwarding(stage, {
						...options,
						stopWindowsTree: stage === pair?.lifecycle || stage === pair?.stress,
					});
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
			pair,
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
