import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { deepEqual, rejects, throws } from "node:assert/strict";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { createDevCommands, parseDevArgs } from "./dev.ts";
import { createMatrixDevCommands } from "./dev-matrix.ts";
import packageConfig from "../hutch.config.ts";
import kitchenConfig from "../../kitchen/hutch.config.ts";
import { createReleaseCheckCommands } from "./check-release.ts";
import { createTestRunDiagnostics } from "./test-run-diagnostics.mjs";
import {
	createVmTestCommands,
	planWindowsVmOverlap,
	parseVmTestArgs,
	releaseVmCoverage,
	validateWindowDiagnosticReport,
	runVmTestCommands,
	VM_MAIN_PROCESSES,
	VM_WEBVIEWS,
	VM_WINDOWS_GPU_TEST_NAMES,
} from "./test-vm.ts";

function assert(condition: unknown, message: string): asserts condition {
	if (!condition) throw new Error(message);
}

function assertArray(actual: string[], expected: string[], message: string) {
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
	/"test:vm":\s*\["hutch", "scripts\/test-vm\.ts"\]/.test(hutchConfig),
	"test:vm should use the failure-collecting VM test runner",
);
const vmWorkflow = readFileSync(new URL("../../.github/workflows/test-vm.yml", import.meta.url), "utf8");
assert(vmWorkflow.includes("ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING: ${{ startsWith(matrix.runner, 'windows-') && vars.ELECTROBUN_WINDOWS_SIGNING_TESTS == '1' && '1' || '0' }}"),
	"Signed lifecycle CI must require the Windows rollout gate while the published Hutch pin lacks signing support");
assert(/disable_window_phase_sampling:\s*\n\s*description:[^\n]*\n\s*type: boolean\s*\n\s*default: false/.test(vmWorkflow),
	"The phase sampling comparison should be an explicit opt-out in the existing workflow");
assert(vmWorkflow.includes("ELECTROBUN_SAMPLE_WINDOW_STALLS: ${{ inputs.disable_window_phase_sampling && '0' || '1' }}"),
	"The workflow must record whether target-attaching phase sampling is disabled");
assert(vmWorkflow.includes("group: test-vm-${{ github.ref }}${{ inputs.macos_window_only && '-macos-window' || inputs.windows_gpu_only && '-windows-gpu' || '' }}${{ inputs.disable_window_phase_sampling && '-no-phase-sampling' || '' }}"),
	"The no-sampling comparison must run independently without replacing the baseline run's concurrency group");
assert(/macos_intel_graphics_only:\s*\n\s*description:[^\n]*\n\s*type: boolean\s*\n\s*default: false/.test(vmWorkflow),
	"Intel graphics diagnostics must be opt-in");
assert(vmWorkflow.includes("(inputs.macos_intel_only || inputs.macos_intel_graphics_only) && '[{\"runner\":\"macos-15-intel\",\"arch\":\"x64\"}]'"),
	"Intel graphics diagnostics must select only the native Intel desktop runner");
assert(vmWorkflow.includes("run: hutch test:vm --macos-intel-graphics-only"),
	"The focused workflow must use the tested VM command planner");
assert(vmWorkflow.includes("if: runner.os != 'Linux' && !(github.event_name == 'workflow_dispatch' && inputs.macos_intel_graphics_only)"),
	"Only a focused manual dispatch may bypass the full macOS VM suite");
for (const workflow of ["test-vm.yml", "release.yml", "source-desktop-smoke.yml"]) {
	const source = readFileSync(new URL(`../../.github/workflows/${workflow}`, import.meta.url), "utf8");
	assert(!/\brm\s+[^\n]*\/Library\/Developer\/CoreSimulator\/(?:Caches|Profiles\/Runtimes)(?=["'\s]|$)/.test(source),
		`${workflow} must preserve system simulator caches: deleting them triggers background cache rebuilds while desktop tests run`);
	assert(source.includes('sudo rm -rf "$resolved_xcode_root"') &&
		source.includes('if [[ "$resolved_xcode_root" != "$selected_xcode_root" ]]; then'),
		`${workflow} should retain guarded cleanup of unused Xcode installations`);
}

const packageDir = join("C:\\work tree", "electrobun", "package");
const kitchenDir = join("C:\\work tree", "electrobun", "kitchen");
const hutchBinary = "hutch";
const comSpec = "C:\\Windows\\System32\\cmd.exe";
const windowsCommands = createDevCommands({
	hutchBinary,
	packageDir,
	kitchenDir,
	platform: "win32",
	comSpec,
	devArgs: ["--watch"],
});

assert(windowsCommands.length === 3, "Windows dev plan should have three commands");
assert(windowsCommands[0]?.command === hutchBinary, "Package build should use resolved Hutch");
assertArray(windowsCommands[0]?.args ?? [], [join(packageDir, "build.ts")], "Package build argv");
assert(windowsCommands[0]?.cwd === packageDir, "Package build cwd mismatch");
assert(windowsCommands[1]?.command === comSpec, "Windows npm install should use ComSpec");
assertArray(
	windowsCommands[1]?.args ?? [],
	["/D", "/S", "/C", "npm.cmd", "install"],
	"Windows npm install argv",
);
assert(windowsCommands[1]?.cwd === kitchenDir, "Kitchen npm install cwd mismatch");
assert(windowsCommands[2]?.command === hutchBinary, "Kitchen launch should reuse resolved Hutch");
assertArray(
	windowsCommands[2]?.args ?? [],
	["electrobun", "dev", "--watch"],
	"Kitchen launch argv",
);
assert(windowsCommands[2]?.cwd === kitchenDir, "Kitchen launch cwd mismatch");
assert(
	windowsCommands[2]?.env?.HUTCH_ELECTROBUN_DEVKIT_ROOT ===
		join(packageDir, "dist"),
	"Kitchen launch should use the freshly built Electrobun devkit",
);
assert(
	windowsCommands[0]?.env === undefined,
	"Package build should not receive the devkit override",
);
assert(
	windowsCommands[1]?.env === undefined,
	"Kitchen install should not receive the devkit override",
);

const posixCommands = createDevCommands({
	hutchBinary: "/tmp/hutch",
	packageDir: "/tmp/electrobun/package",
	kitchenDir: "/tmp/electrobun/kitchen",
	platform: "linux",
});
assert(posixCommands[1]?.command === "npm", "POSIX npm install should execute npm directly");
assertArray(posixCommands[1]?.args ?? [], ["install"], "POSIX npm install argv");

const localArgs = parseDevArgs(["--watch", "--local"]);
assert(localArgs.local, "Local dev args should enable local stack mode");
assertArray(localArgs.devArgs, ["--watch"], "Local flag should not reach Electrobun");

const localCommands = createDevCommands({
	hutchBinary: "/tmp/hutch",
	packageDir: "/tmp/electrobun/package",
	kitchenDir: "/tmp/electrobun/kitchen",
	platform: "linux",
	devArgs: localArgs.devArgs,
	skipPackageBuild: true,
});
assert(localCommands.length === 2, "Prepared local dev plan should skip package rebuild");
assert(localCommands[0]?.label === "Install Kitchen dependencies", "Local install step mismatch");
assert(localCommands[1]?.label === "Launch Kitchen development app", "Local launch step mismatch");
assertArray(
	localCommands[1]?.args ?? [],
	["electrobun", "dev", "--watch"],
	"Local launch argv",
);
assert(
	localCommands[1]?.env?.HUTCH_ELECTROBUN_DEVKIT_ROOT ===
		join("/tmp/electrobun/package", "dist"),
	"Local-stack Kitchen launch should use the freshly built Electrobun devkit",
);

const matrixCommands = createMatrixDevCommands({
	hutchBinary,
	packageDir,
	kitchenDir,
	platform: "win32",
	comSpec,
	matrixArgs: ["--full", "--jobs=2"],
});
assert(matrixCommands.length === 3, "Matrix dev plan should prepare package and Kitchen");
assert(matrixCommands[2]?.label === "Run Kitchen interactive matrix", "Matrix label mismatch");
assertArray(
	matrixCommands[2]?.args ?? [],
	["scripts/kitchen-matrix.ts", "--full", "--jobs=2"],
	"Matrix runner argv",
);

const localMatrixCommands = createMatrixDevCommands({
	hutchBinary,
	packageDir,
	kitchenDir,
	platform: "linux",
	matrixArgs: ["--launch-only"],
	skipPackageBuild: true,
});
assert(localMatrixCommands.length === 2, "Local matrix plan should skip package rebuild");
assertArray(
	localMatrixCommands[1]?.args ?? [],
	["scripts/kitchen-matrix.ts", "--launch-only"],
	"Local matrix runner argv",
);
assert(
	localMatrixCommands[1]?.env?.HUTCH_ELECTROBUN_DEVKIT_ROOT ===
		join(packageDir, "dist"),
	"Kitchen matrix should preserve the local Electrobun devkit override",
);

const vmTestCommands = createVmTestCommands({ hutchBinary, packageDir, platform: "linux", arch: "x64" });
const linuxCefScript = "scripts/test-linux-cef-lifecycle.mjs";
assert(!parseVmTestArgs([]).cottontailOnly, "Cottontail-only diagnostics require an explicit local flag");
for (const flag of ["--release-validation", "--architecture-only", "--macos-window-only", "--macos-intel-graphics-only", "--windows-gpu-only"]) {
	throws(() => parseVmTestArgs(["--cottontail-only", flag]), /only one/);
}
const cottontailPlan = { hutchBinary, packageDir, kitchenDir, cottontailOnly: true };
throws(() => createVmTestCommands({ ...cottontailPlan, excludeCottontail: true }), /ELECTROBUN_CI_EXCLUDE_COTTONTAIL/);
throws(() => createVmTestCommands({ ...cottontailPlan, releaseValidation: true }), /only one/);
throws(() => createVmTestCommands({ ...cottontailPlan, platform: "linux", arch: "ia32" }), /coverage policy/);
for (const platform of ["darwin", "linux", "win32"] as const) {
	for (const arch of ["x64", "arm64"]) for (const reuse of [false, true]) {
		const target = `${platform}/${arch} Cottontail ${reuse ? "reuse" : "fresh"}`;
		const selection = parseVmTestArgs(["--cottontail-only", ...(reuse ? ["--reuse-devkit"] : [])]);
		const commands = createVmTestCommands({ hutchBinary, packageDir, kitchenDir, platform, arch, ...selection });
		assert(!commands.some(command => command.args[0] === linuxCefScript), `${target} cannot reuse a stale Bun app`);
		const verify = commands[reuse ? 0 : 1]!;
		if (!reuse) assertArray(commands[0]!.args, ["build.ts", "--core-only"], `${target} builds the native devkit`);
		assertArray(verify.args, ["scripts/verify-architecture-devkit.mjs"], `${target} checks the devkit before reuse`);
		const build = commands[reuse ? 2 : 3]!;
		assertArray(build.args, ["scripts/kitchen-matrix.ts", "--build-only", "--with=cottontail:system,cottontail:cef", "--jobs=1"],
			`${target} builds both variants from current sources`);
		const launches = commands.filter(c => c.args.includes("--launch-only"));
		assertArray(launches.map(c => c.args.join(" ")), ["system", "cef"].map(renderer =>
			`scripts/kitchen-matrix.ts --launch-only --with=cottontail:${renderer} --timeout=1200`), `${target} runs bounded desktop suites`);
		for (const c of launches) {
			assert(c.env?.AUTO_RUN === "1" && c.env.ELECTROBUN_KITCHEN_COVERAGE === "full", `${target} runs all automated tests`);
			for (const key of ["AUTO_RUN_CATEGORY", "AUTO_RUN_TEST_NAME", "AUTO_RUN_WGPU"]) {
				assert(Object.hasOwn(c.env, key) && c.env[key] === undefined, `${target} clears inherited ${key}`);
			}
		}
		const rpc = commands.filter(c => c.args[0] === "scripts/test-native-rpc.mjs");
		assertArray(rpc.map(c => c.env!.ELECTROBUN_NATIVE_RPC_RENDERERS!), ["native", "cef"], `${target} checks both RPC backends`);
		assert(rpc.every(c => c.env?.ELECTROBUN_NATIVE_RPC_MAINS === "cottontail"), `${target} cannot fall back to Bun`);
		assert([build, ...launches, ...rpc].every(c => c.env?.HUTCH_BINARY === hutchBinary &&
			c.env.HUTCH_ELECTROBUN_DEVKIT_ROOT === join(packageDir, "dist")), `${target} uses the selected local devkit`);
		for (const failed of [commands[0]!, verify, build, launches[0]!, rpc[0]!]) {
			const attempted: string[] = [];
			await runVmTestCommands(commands, async c => {
				attempted.push(c.label);
				if (c === failed) throw new Error("simulated failure");
			}, () => {});
			if (failed === verify || failed === commands[0]) {
				assertArray(attempted, commands.slice(0, commands.indexOf(failed) + 1).map(c => c.label), `${target} blocks stale builds`);
			} else if (failed === build) {
				assert(launches.every(c => !attempted.includes(c.label)), `${target} blocks stale Kitchen launches`);
				assert(rpc.every(c => attempted.includes(c.label)), `${target} still exercises independent RPC`);
			} else {
				assertArray(attempted, commands.map(c => c.label), `${target} retains independent diagnostics`);
			}
		}
	}
}
assert(!parseVmTestArgs([]).macosIntelGraphicsOnly, "No arguments must retain the complete suite");
assert(!parseVmTestArgs([]).macosWindowOnly, "No arguments must not select window diagnostics");
assert(!parseVmTestArgs([]).windowsGpuOnly, "No arguments must not select Windows GPU diagnostics");
assert(parseVmTestArgs(["--windows-gpu-only"]).windowsGpuOnly, "The Windows GPU flag should select the focused plan");
for (const otherFlag of ["--macos-window-only", "--macos-intel-graphics-only"]) {
	let rejectedConflict = false;
	try { parseVmTestArgs(["--windows-gpu-only", otherFlag]); } catch { rejectedConflict = true; }
	assert(rejectedConflict, `Windows GPU diagnostics must reject ${otherFlag}`);
}
assert(parseVmTestArgs(["--macos-intel-graphics-only"]).macosIntelGraphicsOnly, "The explicit diagnostic flag should select the focused plan");
assert(parseVmTestArgs(["--macos-window-only"]).macosWindowOnly, "The explicit window flag should select the window plan");
let rejectedConflictingVmArgs = false;
try { parseVmTestArgs(["--macos-window-only", "--macos-intel-graphics-only"]); } catch { rejectedConflictingVmArgs = true; }
assert(rejectedConflictingVmArgs, "Graphics and window diagnostics must be mutually exclusive");
let rejectedUnknownVmArg = false;
try { parseVmTestArgs(["--macos-intel-graphics-onyl"]); } catch { rejectedUnknownVmArg = true; }
assert(rejectedUnknownVmArg, "A misspelled diagnostic flag must fail instead of launching a full matrix");
for (const [platform, arch] of [["linux", "x64"], ["win32", "arm64"], ["darwin", "ia32"]] as const) {
	let rejectedWrongWindowHost = false;
	try { createVmTestCommands({ hutchBinary, packageDir, platform, arch, macosWindowOnly: true }); }
	catch { rejectedWrongWindowHost = true; }
	assert(rejectedWrongWindowHost, `Window diagnostics must reject ${platform}/${arch}`);
}
let rejectedConflictingVmPlan = false;
try { createVmTestCommands({ hutchBinary, packageDir, platform: "darwin", arch: "x64", macosWindowOnly: true, macosIntelGraphicsOnly: true }); }
catch { rejectedConflictingVmPlan = true; }
assert(rejectedConflictingVmPlan, "Direct planner callers must also reject conflicting modes");
for (const arch of ["x64", "arm64"]) {
	const reportDir = join(packageDir, "diagnostic reports");
	const windowCommands = createVmTestCommands({ hutchBinary, packageDir, platform: "darwin", arch, macosWindowOnly: true, reportDir });
	assert(windowCommands.length === 6, `${arch} should build, verify, and run four independent window fixtures`);
	assertArray(windowCommands[0]!.args, ["build.ts", "--core-only"], `${arch} must build native core, wrapper, preloads and manifest from source`);
	assert(windowCommands[0]!.command === hutchBinary && windowCommands[0]!.cwd === packageDir,
		`${arch} must build the checked-out package through the resolved Hutch`);
	assertArray(windowCommands[1]!.args, ["scripts/verify-macho-deployment-target.js", `--arch=${arch}`, join(packageDir, "dist")],
		`${arch} must audit the actual new devkit architecture and deployment target`);
	assert(windowCommands[1]!.requires === windowCommands[0]!.label, `${arch} must not verify an old devkit after a failed build`);
	assertArray(windowCommands.slice(2).flatMap(command => command.args), [
		"scripts/test-macos-window-input-os.mjs", "--runtime=bun",
		"scripts/test-macos-window-input-os.mjs", "--runtime=cottontail",
		"scripts/test-macos-window-display.mjs", "--runtime=bun",
		"scripts/test-macos-window-display.mjs", "--runtime=cottontail",
	], `${arch} must exercise both actual fixtures independently for both runtimes`);
	const reports: string[] = [];
	for (const command of windowCommands.slice(2)) {
		assert(command.command === "node" && command.cwd === packageDir, `${arch} fixtures must use the existing integration runners`);
		assert(command.requires === windowCommands[1]!.label, `${arch} fixtures must depend on successful devkit verification`);
		assert(command.env?.HUTCH_ELECTROBUN_DEVKIT_ROOT === join(packageDir, "dist") && command.env?.HUTCH_BINARY === hutchBinary,
			`${arch} fixtures must consume the new devkit using the selected Hutch`);
		assert(command.env?.ELECTROBUN_REQUIRE_OS_INPUT === (command.args[0]!.includes("input-os") ? "1" : undefined),
			`${arch} focused physical-input validation must require event injection permission`);
		reports.push(command.env?.ELECTROBUN_WINDOW_INPUT_REPORT ?? command.env?.ELECTROBUN_WINDOW_DISPLAY_REPORT ?? "");
	}
	assertArray(reports, ["input-os-bun.json", "input-os-cottontail.json", "display-bun.json", "display-cottontail.json"].map(name => join(reportDir, name)),
		`${arch} must retain each fixture report separately`);
	for (const failedStage of [windowCommands[0]!, windowCommands[1]!]) {
		const attempted: string[] = [];
		await runVmTestCommands(windowCommands, async command => {
			attempted.push(command.label);
			if (command === failedStage) throw new Error("build or target validation failed");
		}, () => {});
		assertArray(attempted, windowCommands.slice(0, failedStage === windowCommands[0] ? 1 : 2).map(command => command.label),
			`${arch} build and verification failures must prevent every stale fixture launch`);
	}
	const attemptedAfterInputFailure: string[] = [];
	const failures = await runVmTestCommands(windowCommands, async command => {
		attemptedAfterInputFailure.push(command.label);
		if (command === windowCommands[2]) throw new Error("Bun physical drag regression");
	}, () => {});
	assertArray(attemptedAfterInputFailure, windowCommands.map(command => command.label),
		`${arch} a failed Bun input fixture must preserve Cottontail and both display results`);
	assertArray(failures.map(failure => failure.command.label), [windowCommands[2]!.label], `${arch} should report the exact failed fixture`);
}
const windowReportRoot = mkdtempSync(join(tmpdir(), "electrobun-window-report-contract-"));
try {
	const path = join(windowReportRoot, "report.json");
	for (const [variable, passing, skipped] of [
		["ELECTROBUN_WINDOW_INPUT_REPORT", { passed: true }, {}],
		["ELECTROBUN_WINDOW_DISPLAY_REPORT", { status: "passed" }, { status: "skipped", skipReason: "virtual display unavailable" }],
	] as const) {
		const command = { label: "Window diagnostic", command: "node", args: [], cwd: packageDir, env: { [variable]: path } };
		writeFileSync(path, JSON.stringify(passing));
		validateWindowDiagnosticReport(command);
		for (const report of [skipped, { status: "failed", passed: false, error: "cleanup failed" }]) {
			writeFileSync(path, JSON.stringify(report));
			let rejectedNonPassingReport = false;
			try { validateWindowDiagnosticReport(command); } catch { rejectedNonPassingReport = true; }
			assert(rejectedNonPassingReport, `${variable} must not count an unsupported or failed fixture as a pass`);
		}
	}
} finally { rmSync(windowReportRoot, { recursive: true, force: true }); }
for (const [platform, arch] of [["darwin", "arm64"], ["linux", "x64"], ["win32", "x64"]] as const) {
	let rejectedWrongHost = false;
	try { createVmTestCommands({ hutchBinary, packageDir, platform, arch, macosIntelGraphicsOnly: true }); }
	catch { rejectedWrongHost = true; }
	assert(rejectedWrongHost, `Intel-only graphics diagnostics must reject ${platform}/${arch}`);
}
const graphicsCommands = createVmTestCommands({ hutchBinary, packageDir, kitchenDir, platform: "darwin", arch: "x64", macosIntelGraphicsOnly: true });
assert(graphicsCommands.length === 5, "Focused diagnostics should only build, verify, and run the two CEF variants");
const graphicsBuild = graphicsCommands[0]!;
assertArray(graphicsBuild.args, ["dev:matrix", "--build-only", "--with=bun:cef,cottontail:cef", "--jobs=1"],
	"Focused builds must include both CEF runtimes and serialize their packaging");
const graphicsBuildPlan = createMatrixDevCommands({ hutchBinary, packageDir, kitchenDir, platform: "darwin", matrixArgs: graphicsBuild.args.slice(1) });
assertArray(graphicsBuildPlan[0]!.args, [join(packageDir, "build.ts")], "The focused plan must compile a fresh native devkit before packaging either app");
for (const [index, main] of ["bun", "cottontail"].entries()) {
	const verification = graphicsCommands[1 + index * 2]!;
	const launch = graphicsCommands[2 + index * 2]!;
	assertArray(verification.args, ["scripts/verify-macho-deployment-target.js", "--arch=x64", join(kitchenDir, "build", "matrix", `${main}-cef`)],
		`${main} must verify actual Intel binaries before launching`);
	assert(verification.requires === graphicsBuild.label && launch.requires === verification.label,
		`${main} must depend on both the fresh build and binary verification`);
	assertArray(launch.args, ["scripts/kitchen-matrix.ts", "--launch-only", `--with=${main}:cef`, "--timeout=1200"],
		`${main} must launch its existing CEF variant with a bounded deadline`);
	assert(launch.env?.AUTO_RUN_CATEGORY === "Babylon" && launch.env?.AUTO_RUN === undefined && launch.env?.AUTO_RUN_TEST_NAME === undefined && launch.env?.AUTO_RUN_WGPU === undefined,
		`${main} must run only the Babylon category and clear competing inherited selectors`);
	assert(launch.env?.HUTCH_ELECTROBUN_DEVKIT_ROOT === join(packageDir, "dist"),
		`${main} must run against the newly built devkit`);
}
const graphicsAttemptsAfterBuildFailure: string[] = [];
const graphicsBuildFailures = await runVmTestCommands(graphicsCommands, async command => {
	graphicsAttemptsAfterBuildFailure.push(command.label);
	throw new Error("native build failed");
}, () => {});
assertArray(graphicsAttemptsAfterBuildFailure, [graphicsBuild.label], "Failed fresh builds must not run stale Intel apps");
assert(graphicsBuildFailures.length === graphicsCommands.length, "Dependent graphics stages must record why they could not run");
const graphicsAttemptsAfterTestFailure: string[] = [];
const graphicsTestFailures = await runVmTestCommands(graphicsCommands, async command => {
	graphicsAttemptsAfterTestFailure.push(command.label);
	if (command === graphicsCommands[2]) throw new Error("Bun CEF regression");
}, () => {});
assertArray(graphicsAttemptsAfterTestFailure, graphicsCommands.map(command => command.label),
	"A Bun CEF failure must preserve independent Cottontail CEF diagnostics");
assertArray(graphicsTestFailures.map(failure => failure.command.label), [graphicsCommands[2]!.label],
	"Focused failures must identify the actual failing runtime");

const gpuSources = ["wgpu-adapter.test.ts", "wgpu-adapter-extended.test.ts", "three-adapter.test.ts", "babylon-adapter.test.ts"].map(name =>
	readFileSync(new URL(`../../kitchen/src/tests/${name}`, import.meta.url), "utf8"),
).join("\n");
assert(VM_WINDOWS_GPU_TEST_NAMES.length === 4, "Focus on native usage, upstream Three, embedded Babylon, and depth attachment readback");
for (const name of VM_WINDOWS_GPU_TEST_NAMES) {
	assert(gpuSources.includes(`name: "${name}"`), `GPU selector must identify a registered real regression: ${name}`);
}
for (const [platform, arch] of [["darwin", "x64"], ["linux", "arm64"], ["win32", "ia32"]] as const) {
	let rejectedHost = false;
	try { createVmTestCommands({ hutchBinary, packageDir, platform, arch, windowsGpuOnly: true }); } catch { rejectedHost = true; }
	assert(rejectedHost, `Windows GPU diagnostics must reject ${platform}/${arch}`);
}
for (const extra of [{ macosWindowOnly: true }, { macosIntelGraphicsOnly: true }]) {
	let rejectedConflict = false;
	try { createVmTestCommands({ hutchBinary, packageDir, platform: "win32", windowsGpuOnly: true, ...extra }); } catch { rejectedConflict = true; }
	assert(rejectedConflict, "Direct Windows GPU planner calls must reject competing focused modes");
}
for (const arch of ["x64", "arm64"]) {
	const gpuCommands = createVmTestCommands({ hutchBinary, packageDir, kitchenDir, platform: "win32", arch, windowsGpuOnly: true });
	assert(gpuCommands.length === 22, `${arch} GPU plan must build and audit the devkit, audit four variants, and run sixteen exact tests`);
	const build = gpuCommands[0]!;
	const devkitAudit = gpuCommands[1]!;
	assertArray(build.args, ["dev:matrix", "--build-only", "--with=bun:system,cottontail:system,bun:cef,cottontail:cef", "--jobs=1"],
		`${arch} must fresh-build exactly four JS variants serially`);
	const buildPlan = createMatrixDevCommands({ hutchBinary, packageDir, kitchenDir, platform: "win32", matrixArgs: build.args.slice(1) });
	assertArray(buildPlan[0]!.args, [join(packageDir, "build.ts")], `${arch} GPU plan must compile a fresh native devkit`);
	assertArray(devkitAudit.args, ["scripts/verify-windows-binary-architecture.mjs", `--arch=${arch}`, join(packageDir, "dist")],
		`${arch} must inspect actual newly built PE architecture`);
	assert(devkitAudit.requires === build.label, "Devkit audit must depend on its successful fresh build");
	for (const [index, variant] of ["bun:system", "cottontail:system", "bun:cef", "cottontail:cef"].entries()) {
		const audit = gpuCommands[2 + index * 5]!;
		const launches = gpuCommands.slice(3 + index * 5, 7 + index * 5);
		const key = variant.replace(":system", "-native").replace(":", "-");
		assertArray(audit.args, ["scripts/verify-windows-binary-architecture.mjs", `--arch=${arch}`, join(kitchenDir, "build", "matrix", key)],
			`${variant} must inspect every packaged executable and DLL`);
		assert(audit.requires === devkitAudit.label, `${variant} must require valid devkit binaries`);
		assertArray(launches.map(command => command.env?.AUTO_RUN_TEST_NAME ?? ""), [...VM_WINDOWS_GPU_TEST_NAMES],
			`${variant} must select all four exact regressions`);
		for (const launch of launches) {
			assertArray(launch.args, ["scripts/kitchen-matrix.ts", "--launch-only", `--with=${variant}`, "--timeout=300"],
				`${variant} must launch its real app with a bounded timeout`);
			assert(launch.requires === audit.label, `${variant} must pass architecture verification before any launch`);
			assert(launch.env?.AUTO_RUN === undefined && launch.env?.AUTO_RUN_CATEGORY === undefined && launch.env?.AUTO_RUN_WGPU === undefined,
				`${variant} must clear competing inherited selectors`);
			assert(launch.env?.HUTCH_ELECTROBUN_DEVKIT_ROOT === join(packageDir, "dist"), `${variant} must use the new native devkit`);
		}
	}
	for (const failedStage of [build, devkitAudit]) {
		const attempted: string[] = [];
		await runVmTestCommands(gpuCommands, async command => {
			attempted.push(command.label);
			if (command === failedStage) throw new Error("native build or architecture failed");
		}, () => {});
		assertArray(attempted, gpuCommands.slice(0, failedStage === build ? 1 : 2).map(command => command.label),
			`${arch} failed build or devkit audit must prevent all stale launches`);
	}
	const failedAudit = gpuCommands[2]!;
	const attemptedAfterAuditFailure: string[] = [];
	await runVmTestCommands(gpuCommands, async command => {
		attemptedAfterAuditFailure.push(command.label);
		if (command === failedAudit) throw new Error("packaged app architecture mismatch");
	}, () => {});
	assertArray(attemptedAfterAuditFailure, gpuCommands.filter(command => command.requires !== failedAudit.label).map(command => command.label),
		`${arch} must block the invalid variant but continue auditing and testing the remaining variants`);
	const attemptedAfterGpuFailure: string[] = [];
	const failures = await runVmTestCommands(gpuCommands, async command => {
		attemptedAfterGpuFailure.push(command.label);
		if (command === gpuCommands[3]) throw new Error("native GPU regression");
	}, () => {});
	assertArray(attemptedAfterGpuFailure, gpuCommands.map(command => command.label), `${arch} must preserve every remaining GPU result after one test fails`);
	assertArray(failures.map(failure => failure.command.label), [gpuCommands[3]!.label], `${arch} must identify the exact failed GPU test`);
}
const armVmCommands = createVmTestCommands({ hutchBinary, packageDir, platform: "win32", arch: "arm64" });
assert(armVmCommands.length === 24, "Windows ARM64 should test ten supported Kitchen variants, thirteen common stages, and Windows uninstaller diagnostics");
assert(armVmCommands[0]!.args.includes("--jobs=1"), "Windows ARM64 builds run serially");
assert(!armVmCommands[0]!.args.some((arg) => arg.includes("odin:")), "Windows ARM64 must not schedule unsupported Odin variants");
const mainProcesses = [...VM_MAIN_PROCESSES];
assertArray(
	mainProcesses,
	["bun", "cottontail", "zig", "rust", "go", "odin"],
	"VM tests should cover every main-process backend",
);
assertArray([...VM_WEBVIEWS], ["system", "cef"], "VM tests should cover both webviews");
const vmVariants = VM_WEBVIEWS.flatMap((webview) =>
	mainProcesses.map((main) => `${main}:${webview}`),
);
assert(
	vmTestCommands.length === 15 + vmVariants.length,
	"VM test plan should include Linux CEF shutdown, updater lifecycles and both hosted-template JavaScript runtimes",
);
const kitchenBuild = vmTestCommands[0];
const expectedBuildArgs = [
	"dev:matrix",
	"--build-only",
	`--with=${vmVariants.join(",")}`,
];
assertArray(
	kitchenBuild?.args ?? [],
	expectedBuildArgs,
	"Kitchen build argv",
);
assert(kitchenBuild?.cwd === packageDir, "Kitchen build should run dev:matrix from package");
assert(kitchenBuild?.env?.AUTO_RUN === undefined, "Builds should not auto-run");
assert(vmTestCommands.every(command => command.env?.ELECTROBUN_DEBUG_FULLSCREEN === undefined),
	"Linux stages should not enable AppKit diagnostics");
assert(armVmCommands.every(command => command.env?.ELECTROBUN_DEBUG_FULLSCREEN === undefined),
	"Windows stages should not enable AppKit diagnostics");
vmVariants.forEach((variant, index) => {
	const command = vmTestCommands[1 + index];
	assertArray(
		command?.args ?? [],
		["scripts/kitchen-matrix.ts", "--launch-only", `--with=${variant}`, "--timeout=1200"],
		`Kitchen ${variant} launch argv`,
	);
	assert(command?.cwd === kitchenDir, `${variant} should launch from Kitchen`);
	assert(command?.env?.AUTO_RUN === "1", `${variant} should receive AUTO_RUN=1`);
	assert(
		command?.env?.HUTCH_ELECTROBUN_DEVKIT_ROOT === join(packageDir, "dist"),
		`${variant} should reuse the local Electrobun devkit`,
	);
	assert(
		command?.requires === kitchenBuild?.label,
		`${variant} should be skipped when the Kitchen build fails`,
	);
});
assert(
	vmTestCommands[1]?.label === "Kitchen automated tests (Bun + system webview)",
	"System-webview launches should be labeled by backend and renderer",
);
const afterKitchen = vmTestCommands.slice(1 + vmVariants.length);
const linuxCef = afterKitchen[0]!;
assertArray(linuxCef.args, [linuxCefScript, kitchenDir], "Linux CEF uses the current Kitchen working tree");
assert(linuxCef.command === "node" && linuxCef.cwd === packageDir && linuxCef.requires === kitchenBuild?.label,
	"Linux CEF lifecycle cannot run against a stale build");
const unitStage = afterKitchen[1];
const kitchenToolingStage = afterKitchen[2];
const sharedUpdaterStage = afterKitchen[3];
const releaseBuild = afterKitchen[4]!;
const releaseVerify = afterKitchen[5]!;
const updaterStage = afterKitchen[6]!;
const zigUpdaterStage = afterKitchen[7]!;
const nativeUpdaterStage = afterKitchen[8];
const releaseStage = afterKitchen[9];
assertArray(unitStage?.args ?? [], ["test:unit"], "Unit and native test argv");
assert(unitStage?.cwd === packageDir, "Unit tests should run from package");
assertArray(kitchenToolingStage?.args ?? [], ["test:tooling"], "Kitchen tooling test argv");
assert(kitchenToolingStage?.cwd === kitchenDir, "Kitchen tooling tests should run from Kitchen");
const standaloneTooling = kitchenConfig.scripts["test:tooling"].split(" && ");
const releaseTooling = kitchenConfig.scripts["test:tooling:release-vm"].split(" && ");
const callbackTasks = (["rust", "go", "zig"] as const).map(language => {
	const task = `test:${language}-webview-observations` as const;
	assertArray(kitchenConfig.scripts[task], ["node", `scripts/test-${language}-webview-observations.mjs`],
		`${language} observations match the release build command`);
	return `hutch ${task}`;
});
assertArray(standaloneTooling.filter(task => callbackTasks.includes(task)), callbackTasks,
	"Standalone tooling retains all three native callback fixtures");
assertArray(releaseTooling, standaloneTooling.filter(task => !callbackTasks.includes(task)),
	"Paired release VM tooling omits only the callback fixtures covered by the release build");
assert(releaseTooling.includes("hutch test:odin-window-size-observation"), "Odin observations stay in VM tooling");
assertArray(sharedUpdaterStage?.args ?? [], ["test:updater-unit"], "Shared updater and all native SDK tests run in CI");
assertArray(releaseBuild.args, ["build:release"], "Build a release devkit independently of Kitchen");
assertArray(releaseVerify.args, ["scripts/verify-architecture-devkit.mjs"], "Check release version and architecture before reuse");
assert(releaseVerify.requires === releaseBuild.label, "A failed build must block devkit verification");
assertArray(updaterStage.args, ["scripts/test-updater-lifecycle.mjs", "--backend=bun"], "Updater lifecycle argv");
assertArray(zigUpdaterStage.args, ["scripts/test-updater-lifecycle.mjs", "--backend=zig"], "Native Zig updater lifecycle runs alongside Bun in CI");
for (const failed of [releaseBuild, releaseVerify, updaterStage]) {
	const attempted: string[] = [];
	const failures = await runVmTestCommands(vmTestCommands, async command => {
		attempted.push(command.label);
		if (command === failed) throw new Error("simulated failure");
	}, () => {});
	assert(failures[0]?.command === failed, "Record the root failure before dependent skips");
	assert(attempted.includes("Native updater tests"), "Independent native tests should always run");
	if (failed === updaterStage) {
		assert(failures.length === 1 && attempted.includes(zigUpdaterStage.label), "Bun failure must not suppress Zig");
	} else {
		assert(!attempted.includes(updaterStage.label) && !attempted.includes(zigUpdaterStage.label) &&
			!attempted.includes("Native-only WebView RPC integration"), "Never launch a partial or unverified release devkit");
	}
}
assert(updaterStage?.env?.ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS === "0", "Bun lifecycle retains ordinary Setup coverage");
assert(zigUpdaterStage?.env?.ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS === "0", "Non-Windows lifecycle must not enable Windows headless coverage");
for (const arch of ["x64", "arm64"]) {
	for (const windowsSigning of [false, true]) {
		const commands = createVmTestCommands({ hutchBinary, packageDir, platform: "win32", arch, windowsSigning });
		const bun = commands.find(command => command.args.includes("--backend=bun"));
		const zig = commands.find(command => command.args.includes("--backend=zig"));
		assert(bun?.env?.ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS === "0", `${arch} Bun retains ordinary Setup whether signed or unsigned`);
		assert(zig?.env?.ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS === (windowsSigning ? "1" : "0"), `${arch} signed Zig opts into headless install before the full updater lifecycle`);
		assert(bun?.env?.ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING === (windowsSigning ? "1" : "0") &&
			zig?.env?.ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING === bun.env.ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING,
			`${arch} both installer paths honor the same signing rollout gate`);
	}
}
assertArray(nativeUpdaterStage?.args ?? [], ["build", "test"], "Native updater unit test argv");
assert(nativeUpdaterStage?.command === join(packageDir, "vendors", "zig", "zig"), "Native updater tests use the packaged Zig compiler");
assert(nativeUpdaterStage?.cwd === join(packageDir, "src", "extractor"), "Native updater tests run from the extractor project");
assert(armVmCommands.find(command => command.label === "Native updater tests")?.command === join(packageDir, "vendors", "zig", "zig.exe"), "Windows updater tests select the executable suffix");
assertArray(releaseStage?.args ?? [], ["check:release"], "Release check argv");
const hostedTemplateStages = vmTestCommands.filter(command => command.args[0] === "test:remote-web-app-template");
assertArray(hostedTemplateStages.map(command => command.env?.ELECTROBUN_REMOTE_TEMPLATE_MAIN ?? ""),
	["bun", "cottontail"], "Hosted template acceptance covers both JavaScript runtimes");
assert(hostedTemplateStages.every(command => command.requires === releaseVerify.label),
	"Hosted template acceptance must use the freshly built devkit");

for (const arch of ["x64", "arm64"]) {
	const windowsCommands = createVmTestCommands({ hutchBinary, packageDir, platform: "win32", arch });
	const diagnosticsStages = windowsCommands.filter(command => command.label === "Windows uninstaller command diagnostics");
	assert(diagnosticsStages.length === 1, `${arch} should run the native Windows uninstaller failure-and-retry regression once`);
	const diagnostics = diagnosticsStages[0]!;
	assert(diagnostics.command === "node", `${arch} should use the existing Node integration runner`);
	assertArray(diagnostics.args, ["scripts/test-windows-uninstaller.mjs"], `${arch} uninstaller diagnostics argv`);
	assert(diagnostics.cwd === packageDir, `${arch} uninstaller diagnostics should run from package`);
	assert(diagnostics.env?.ELECTROBUN_WINDOWS_FOCUS === "command-diagnostics", `${arch} should select the forced-preflight regression`);
	assert(diagnostics.env?.ELECTROBUN_WINDOWS_SKIP_BUILDS === undefined, `${arch} should build and verify native test binaries`);
	assert(diagnostics.requires === undefined, `${arch} should run uninstaller diagnostics even when unrelated Kitchen builds fail`);
}
assert(!vmTestCommands.some(command => command.label === "Windows uninstaller command diagnostics"), "Linux should not schedule Windows-only uninstaller diagnostics");

const attemptedVmStages: string[] = [];
const vmFailures = await runVmTestCommands(
	vmTestCommands,
	async (command) => {
		attemptedVmStages.push(command.label);
		if (command !== releaseStage) throw new Error(`${command.label} failed`);
	},
	() => {},
);
assertArray(
	attemptedVmStages,
	vmTestCommands
		.filter((command) => !command.requires)
		.map((command) => command.label),
	"VM runner should attempt every independent stage after failures and skip dependents",
);
assert(
	vmFailures.length === vmTestCommands.length - 1,
	"VM runner should collect every stage failure, including skipped dependents",
);

const attemptedAfterBuild: string[] = [];
const failuresAfterBuild = await runVmTestCommands(
	vmTestCommands,
	async (command) => {
		attemptedAfterBuild.push(command.label);
		if (command.label.includes("Zig + CEF")) throw new Error("zig:cef hung");
	},
	() => {},
);
assertArray(
	attemptedAfterBuild,
	vmTestCommands.map((command) => command.label),
	"VM runner should launch every variant once the build succeeds",
);
assertArray(
	failuresAfterBuild.map((failure) => failure.command.label),
	["Kitchen automated tests (Zig + CEF)"],
	"VM runner should report the failing CEF backend by name",
);


// Generated native SDK apps must pass the same target contract as the devkit.
// A failed binary check prevents that launch while preserving diagnostics from
// the other backends; a failed build must also skip both dependent stages.
for (const arch of ["x64", "arm64"]) {
	const macCommands = createVmTestCommands({ hutchBinary, packageDir, platform: "darwin", arch });
	for (const command of macCommands) {
		assert(command.env?.ELECTROBUN_DEBUG_FULLSCREEN ===
			(command.label.startsWith("Kitchen automated tests") ? "1" : undefined),
			`${arch} fullscreen diagnostics should be scoped to Kitchen launches`);
	}
	assert(!macCommands.some(command => command.label === "Windows uninstaller command diagnostics"), `${arch} macOS should not schedule Windows-only uninstaller diagnostics`);
	const focus = macCommands.filter(command => command.args[0] === "scripts/test-macos-webview-focus.mjs");
	assert(focus.length === 1 && focus[0]?.requires === releaseVerify.label &&
		focus[0].env?.HUTCH_ELECTROBUN_DEVKIT_ROOT === join(packageDir, "dist"),
		`${arch} WebView focus must use the verified release wrapper`);
	const verifications = macCommands.filter(command => command.label.startsWith("Verify Kitchen macOS binaries"));
	assert(verifications.length === vmVariants.length, `${arch} should validate every system and CEF app bundle`);
	for (const [index, variant] of vmVariants.entries()) {
		const [main, webview] = variant.split(":");
		const verification = verifications[index]!;
		assertArray(verification.args, [
			"scripts/verify-macho-deployment-target.js", `--arch=${arch}`,
			join(kitchenDir, "build", "matrix", `${main}-${webview === "system" ? "native" : "cef"}`),
		], `${arch} ${variant} should verify the generated bundle using the release contract`);
	}
	const failedVerification = verifications.find(command => command.label.includes("Zig + CEF"))!;
	const attempted: string[] = [];
	const failures = await runVmTestCommands(macCommands, async command => {
		attempted.push(command.label);
		if (command === failedVerification) throw new Error("main requires macOS 26.0");
	}, () => {});
	assertArray(failures.map(failure => failure.command.label), [
		failedVerification.label,
		"Kitchen automated tests (Zig + CEF)",
	], `${arch} incompatible SDK binary must fail verification and skip its launch`);
	assert(!attempted.includes("Kitchen automated tests (Zig + CEF)"), `${arch} must not launch an incompatible bundle`);
	assert(attempted.includes("Kitchen automated tests (Odin + CEF)"), `${arch} must continue testing other SDKs`);
	const attemptedAfterFailedBuild: string[] = [];
	await runVmTestCommands(macCommands, async command => {
		attemptedAfterFailedBuild.push(command.label);
		if (command === macCommands[0]) throw new Error("build failed");
	}, () => {});
	assertArray(attemptedAfterFailedBuild, macCommands
		.filter(command => !command.requires || command.requires === releaseBuild.label || command.requires === releaseVerify.label)
		.map(command => command.label),
		`${arch} only Kitchen verification and launches depend on the Kitchen build`);
}

console.log("Electrobun dev command plan passed");

const hiddenInstallerStage = vmTestCommands.find(command => command.label === "Linux hidden-progress installer");
assertArray(hiddenInstallerStage?.args ?? [], ["test:linux-hidden-installer"], "Linux VM verifies hidden-progress success and corrupt-archive failure");

// Release coverage is an explicit policy for all six native targets. Default
// standalone plans remain complete, while CI may independently omit Cottontail.
assert(!parseVmTestArgs([]).releaseValidation, "Standalone VM validation remains full by default");
assert(parseVmTestArgs(["--release-validation"]).releaseValidation, "Release validation is opt-in");
{
	const config = { enabled: true, platform: "win32", arch: "x64", cpus: 16,
		releaseValidation: true, canStopTree: true } as const;
	const serial = createVmTestCommands({ ...config, hutchBinary, packageDir, windowsSigning: true });
	for (const disabled of [{ enabled: false }, { platform: "linux" }, { arch: "arm64" },
		{ cpus: 7 }, { cpus: NaN }, { releaseValidation: false }, { canStopTree: false }]) {
		const plan = planWindowsVmOverlap(serial, { ...config, ...disabled });
		assert(plan.commands === serial && !plan.pair, "Unsupported workers must retain the original serial suite");
	}
	const { commands, pair } = planWindowsVmOverlap(serial, config);
	assert(pair && pair.stress.args[0] === "test:core-synchronization", "Only full Core stress can overlap");
	assert(pair.lifecycle.env?.ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING === "1", "Signed lifecycle stays signed");
	deepEqual(commands, serial.flatMap(stage => stage.label === "Release checks" ?
		createReleaseCheckCommands({ packageDir, hutchBinary, suite: "release-vm" }) : [stage]));
	throws(() => planWindowsVmOverlap(serial.filter(stage => stage.label !== "Release checks"), config));

	const started = new Set();
	let simultaneous = false, active = 0;
	const errors = await runVmTestCommands(commands, async stage => {
		assert(!started.has(stage), "A VM stage ran twice");
		started.add(stage);
		if (stage !== pair.stress && stage !== pair.lifecycle) {
			assert(!active, "Another stage started before the pair finished");
			return;
		}
		active++;
		if (active === 2) simultaneous = true;
		await Promise.resolve();
		active--;
		throw new Error(stage.label);
	}, () => {}, pair);
	assert(simultaneous && started.size === commands.length, "All checks must run despite failures in both workers");
	deepEqual(new Set(errors.map(failure => failure.command)), new Set([pair.stress, pair.lifecycle]));
	assert(errors.length === 2, "Each worker failure should be recorded exactly once");

	const paired = [pair.lifecycle, pair.stress];
	const logs = createTestRunDiagnostics("vm-overlap-fixture", paired);
	try {
		const failures = await runVmTestCommands(paired, command => logs.run(command, async (task, output) => {
			output.onOutput("stdout", Buffer.from(task.label));
			await Promise.resolve();
			output.onOutput("stderr", Buffer.from(task.args[0]));
			if (task === pair.stress) throw Object.assign(new Error("failed stress"), { status: 7 });
		}), failure => logs.recordFailure(failure), pair);
		logs.finish(failures);
		const report = JSON.parse(readFileSync(logs.summaryPath, "utf8"));
		assert(report.status === "failed", "A late failure must fail the pair");
		deepEqual(report.stages.map(({ exitStatus }) => exitStatus), [0, 7]);
		for (const stage of report.stages) {
			assert(stage.finishedAt && stage.durationMs >= 0, "Both timings must be complete");
			assert(readFileSync(stage.stdoutLog, "utf8") === stage.label, "Isolated stdout");
			assert(readFileSync(stage.stderrLog, "utf8") === stage.args[0], "Isolated stderr");
		}
	} finally {
		rmSync(logs.directory, { recursive: true, force: true });
	}

	started.clear();
	await runVmTestCommands(commands, async stage => {
		started.add(stage);
		if (stage.label === pair.lifecycle.requires) throw new Error("devkit verification failed");
	}, () => {}, pair);
	assert(!started.has(pair.lifecycle) && started.has(pair.stress), "No stale launch, independent Core still runs");

	let drained = false;
	await rejects(runVmTestCommands(commands, async stage => {
		if (stage === pair.lifecycle) throw Object.assign(new Error("interrupted"), { status: 130 });
		if (stage === pair.stress) {
			await new Promise<void>(resolve => setImmediate(resolve));
			drained = true;
		}
	}, () => {}, pair), { status: 130 });
	assert(drained, "Finish both process streams before reporting an interruption");
}
for (const flag of ["--macos-window-only", "--macos-intel-graphics-only", "--windows-gpu-only"]) {
	let rejected = false;
	try { parseVmTestArgs(["--release-validation", flag]); } catch { rejected = true; }
	assert(rejected, `Release validation must reject conflicting diagnostic selector ${flag}`);
}
for (const [platform, arch] of [["freebsd", "x64"], ["linux", "riscv64"], ["darwin", "ia32"]] as const) {
	let rejected = false;
	try { createVmTestCommands({ hutchBinary, packageDir, platform, arch, releaseValidation: true }); } catch { rejected = true; }
	assert(rejected, `A new target needs an explicit coverage policy: ${platform}/${arch}`);
}

for (const [platform, arch] of [["linux", "x64"], ["darwin", "arm64"], ["win32", "x64"]] as const) {
	const target = `${platform}/${arch}`;
	assert(releaseVmCoverage(platform, arch) === "full", `${target} owns full OS behavior`);
	const commands = createVmTestCommands({ hutchBinary, packageDir, platform, arch,
		releaseValidation: true, excludeCottontail: true, windowsSigning: true });
	const paired = createVmTestCommands({ hutchBinary, packageDir, platform, arch,
		releaseValidation: true, callbackTestsInBuild: true, excludeCottontail: true, windowsSigning: true });
	assertArray(paired.map(command => command.args.join(" ")),
		commands.map(command => command.args[0] === "test:tooling" ? "test:tooling:release-vm" : command.args.join(" ")),
		`${target} sharing callback tests changes only the tooling selection`);
	assert(!JSON.stringify(commands).toLowerCase().includes("cottontail"), `${target} excludes Cottontail CI execution`);
	for (const task of ["test:unit", "test:tooling", "test:updater-unit", "build:release", "scripts/verify-architecture-devkit.mjs"]) {
		assert(commands.filter(command => command.args[0] === task).length === 1, `${target} retains full ${task}`);
	}
	assert(commands.some(command => command.args[0] === "scripts/test-macos-webview-focus.mjs") === (platform === "darwin"),
		`${target} runs the AppKit WebView focus fixture only on macOS`);
	assert(commands.filter(command => command.args[0] === linuxCefScript).length === (platform === "linux" ? 1 : 0),
		`${target} runs the CEF browser shutdown fixture once on Linux only`);
	const lifecycles = commands.filter(command => command.args[0] === "scripts/test-updater-lifecycle.mjs");
	assertArray(lifecycles.map(command => command.args.slice(1).join(" ")), ["--backend=bun", "--backend=zig"],
		`${target} runs both full lifecycles against the shared build`);
	assert(lifecycles.every(command => command.command === "node" && command.cwd === packageDir &&
		command.requires === releaseVerify.label && command.env?.HUTCH_ELECTROBUN_DEVKIT_ROOT === join(packageDir, "dist") &&
		command.env.HUTCH_BINARY === hutchBinary), `${target} pins the verified release and launcher for each backend`);
	const launches = commands.filter(command => command.args.includes("--launch-only"));
	assert(launches.length === 10, `${target} retains all five supported SDKs on both renderers`);
	for (const launch of launches) {
		assert(launch.env?.AUTO_RUN === "1" && launch.env?.ELECTROBUN_KITCHEN_COVERAGE === "full", `${target} runs complete Kitchen suites`);
		for (const selector of ["AUTO_RUN_TEST_NAME", "AUTO_RUN_CATEGORY", "AUTO_RUN_WGPU"]) {
			assert(Object.hasOwn(launch.env ?? {}, selector) && launch.env?.[selector] === undefined, `${target} removes inherited ${selector}`);
		}
	}
	assertArray(commands.find(command => command.label === "Release checks")!.args,
		["scripts/check-release.ts", "release-vm"], `${target} retains full release VM checks`);
	assert(commands.find(command => command.args[0] === "test:native-rpc")?.env?.ELECTROBUN_NATIVE_RPC_MAINS === "bun,bun-aot", `${target} runs Bun renderer RPC in both runtime modes`);
}

assert(parseVmTestArgs(["--architecture-only", "--reuse-devkit"]).architectureOnly, "Explicit architecture mode reuses the current release devkit");
for (const args of [["--architecture-only"], ["--reuse-devkit"], ["--architecture-only", "--reuse-devkit", "--windows-gpu-only"]]) {
	let rejected = false;
	try { parseVmTestArgs(args); } catch { rejected = true; }
	assert(rejected, `Reject ambiguous/incomplete architecture mode: ${args}`);
}
for (const [platform, arch] of [["linux", "arm64"], ["darwin", "x64"], ["win32", "arm64"]] as const) {
	const target = `${platform}/${arch}`;
	assert(releaseVmCoverage(platform, arch) === "architecture", `${target} is a secondary target`);
	const explicitFull = createVmTestCommands({ hutchBinary, packageDir, platform, arch, releaseValidation: true });
	assert(explicitFull.some(command => command.args[0] === "test:unit"), `${target} an independent full release validation remains available`);
	const commands = createVmTestCommands({ hutchBinary, packageDir, kitchenDir, platform, arch,
		architectureOnly: true, reuseDevkit: true, excludeCottontail: true, windowsSigning: true });
	const serialized = JSON.stringify(commands);
	for (const forbidden of ["dev:matrix", "test:unit", "test:tooling", "test:updater-unit", "check-release.ts", "cottontail"]) {
		assert(!serialized.includes(forbidden), `${target} architecture checks must exclude broad ${forbidden}`);
	}
	assert(!commands.some(command => command.env?.AUTO_RUN === "1"), `${target} never launches a whole Kitchen suite`);
	assert(commands[0]!.args[0] === "scripts/verify-architecture-devkit.mjs", `${target} verifies the current release devkit first`);
	const attempted: string[] = [];
	const failures = await runVmTestCommands(commands, async command => {
		attempted.push(command.label);
		if (command === commands[0]) throw new Error("devkit identity/architecture mismatch");
	}, () => {});
	assertArray(attempted, [commands[0]!.label], `${target} an invalid devkit blocks all dependent builds/launches`);
	assert(failures.length === commands.length, `${target} every blocked stage is reported as failure`);
	const gpuBuild = commands.find(command => command.args.includes("--build-only"))!;
	assert(gpuBuild.args.includes("--with=bun:system,bun:cef"), `${target} builds only two Bun GPU fixtures against release outputs`);
	const rpc = commands.find(command => command.args[0] === "scripts/test-native-rpc.mjs");
	assert(rpc?.env?.ELECTROBUN_NATIVE_RPC_MAINS === "bun,bun-aot" && rpc.env.ELECTROBUN_NATIVE_RPC_RENDERERS === "native,cef",
		`${target} runs native and CEF RPC with interpreted and compiled Bun`);
	const linuxCefChecks = commands.filter(command => command.args[0] === linuxCefScript);
	assert(linuxCefChecks.length === (platform === "linux" ? 1 : 0), `${target} schedules the Linux-only CEF fixture`);
	if (platform === "linux") {
		assert(linuxCefChecks[0]!.requires === "Verify Bun cef GPU fixture binaries",
			"Linux ARM64 must verify the staged CEF app before checking browser shutdown");
	}
	const launches = commands.filter(command => command.args.includes("--launch-only"));
	assert(launches.length === 2, `${target} keeps one strict GPU readback per renderer`);
	for (const launch of launches) {
		assert(launch.env?.AUTO_RUN_TEST_NAME === "WebGPU adapter: same-size reconfiguration preserves requested texture usage", `${target} selects the real native surface pixel assertion`);
		assert(launch.env?.AUTO_RUN === undefined && launch.env?.AUTO_RUN_CATEGORY === undefined && launch.env?.AUTO_RUN_WGPU === undefined, `${target} removes competing GPU selectors`);
		assert(launch.env?.ELECTROBUN_KITCHEN_COVERAGE === "full", `${target} clears legacy architecture selectors before exact selection`);
	}
	const smoke = commands.find(command => command.args[0] === "scripts/test-updater-lifecycle.mjs")!;
	assertArray(smoke.args, ["scripts/test-updater-lifecycle.mjs", "--backend=zig", "--focus=install-uninstall",
		...(platform === "darwin" ? ["--macos-expanded"] : [])], `${target} installs/starts/uninstalls one version without rebuilding package or exercising update behavior`);
	assert(smoke.env?.HUTCH_ELECTROBUN_DEVKIT_ROOT === join(packageDir, "dist"), `${target} lifecycle uses shipped native binaries`);
	assert(smoke.env?.ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING === (platform === "win32" ? "1" : "0"), `${target} retains Windows signing rollout gate`);
	const lifecycleCommands = commands.filter(command => command.args[0] === "scripts/test-updater-lifecycle.mjs");
	assert(lifecycleCommands.length === (platform === "win32" ? 2 : 1), `${target} adds update regressions only to secondary Windows coverage`);
	if (platform === "win32") {
		const update = lifecycleCommands.find(command => command.args.includes("--backend=bun"))!;
		assertArray(update.args, ["scripts/test-updater-lifecycle.mjs", "--backend=bun", "--focus=update"],
			`${target} runs the canonical Bun update scenarios without opt-in regression selectors`);
		assert(update.command === "node" && update.cwd === packageDir,
			`${target} runs the lifecycle directly without rebuilding or fetching a different devkit`);
		assert(update.env?.HUTCH_ELECTROBUN_DEVKIT_ROOT === join(packageDir, "dist") && update.env?.HUTCH_BINARY === hutchBinary,
			`${target} update fixtures use the current release binaries and selected Hutch`);
		assert(update.requires === commands[0]!.label, `${target} update execution requires verified release identity and architecture`);
		assert(update.env?.ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING === "1" && update.env?.ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS === "0",
			`${target} Bun retains normal signed Setup while Zig separately covers headless installation`);
	}
	assert(commands.some(command => command.args.join(" ") === "scripts/core-synchronization-stress.mjs --architecture"), `${target} explicitly narrows repeated Core tests`);
	const standalone = createVmTestCommands({ hutchBinary, packageDir, platform, arch, excludeCottontail: true });
	assert(standalone.some(command => command.args[0] === "test:unit") && standalone.some(command => command.args[0] === "test:tooling"), `${target} ordinary standalone VM validation remains full`);
}
for (const [platform, arch] of [["linux", "x64"], ["darwin", "arm64"], ["win32", "x64"]] as const) {
	let rejected = false;
	try { createVmTestCommands({ hutchBinary, packageDir, platform, arch, architectureOnly: true, reuseDevkit: true }); } catch { rejected = true; }
	assert(rejected, `${platform}/${arch} cannot substitute architecture-only checks for full release coverage`);
}
const unsignedArchitectureCommands = createVmTestCommands({ hutchBinary, packageDir, platform: "win32", arch: "arm64",
	architectureOnly: true, reuseDevkit: true, windowsSigning: false });
const unsignedArchitectureSmoke = unsignedArchitectureCommands.find(command => command.args[0] === "scripts/test-updater-lifecycle.mjs")!;
assert(unsignedArchitectureSmoke.label === "Zig install/start/uninstall smoke" &&
	unsignedArchitectureSmoke.env?.ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING === "0" &&
	unsignedArchitectureSmoke.env?.ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS === "0",
	"An unsigned smoke must not claim signed/headless coverage");
const unsignedArchitectureUpdate = unsignedArchitectureCommands.find(command => command.args.includes("--backend=bun") && command.args.includes("--focus=update"))!;
assert(unsignedArchitectureUpdate.env?.ELECTROBUN_UPDATER_E2E_WINDOWS_SIGNING === "0" &&
	unsignedArchitectureUpdate.env?.ELECTROBUN_UPDATER_E2E_WINDOWS_HEADLESS === "0",
	"Unsigned secondary Windows still runs real update regressions through normal Setup");

for (const options of [
	{ platform: "darwin", arch: "x64", macosIntelGraphicsOnly: true },
	{ platform: "darwin", arch: "arm64", macosWindowOnly: true },
	{ platform: "win32", arch: "arm64", windowsGpuOnly: true },
] as const) {
	const commands = createVmTestCommands({ hutchBinary, packageDir, ...options, excludeCottontail: true });
	assert(!JSON.stringify(commands).toLowerCase().includes("cottontail"), "Focused CI diagnostics also exclude Cottontail variants");
	assert(commands.length > 2, "Cottontail exclusion cannot leave an empty focused diagnostic");
	assert(commands.filter(command => command.args.includes("--launch-only")).every(command => command.env?.ELECTROBUN_KITCHEN_COVERAGE === "full"), "Focused diagnostics clear inherited architecture selection before applying their explicit test/category");
}

const fullUnitCommands = packageConfig.scripts["test:unit"].split(" && ");
const desktopContracts = packageConfig.scripts["test:desktop-contracts"].split(" ").slice(2);
const unitRoots = fullUnitCommands[0]!.split(" ").slice(2);
for (const file of desktopContracts) {
	assert(file.endsWith(".test.ts") && existsSync(new URL(`../${file}`, import.meta.url)), `Missing desktop contract: ${file}`);
	assert(unitRoots.some(root => file === root || file.startsWith(root + "/")), `test:unit must cover preflight contract: ${file}`);
}
for (const required of ["src/shared/linux-x11-geometry.test.ts", "src/sdks/main/__tests__/uiLifecycle.test.ts",
	"src/sdks/main/core/desktop.test.ts", "src/sdks/main/core/WebviewPolicy.test.ts"]) {
	assert(desktopContracts.includes(required), `Missing preflight contract: ${required}`);
}
const nativeUnitCommands = packageConfig.scripts["test:unit-native"].split(" && ");
assertArray(nativeUnitCommands.slice(1), fullUnitCommands.slice(1), "Architecture unit validation preserves the entire platform-native fixture tail");
const nativeUnitFiles = nativeUnitCommands[0]!.split(" ").slice(2);
for (const file of nativeUnitFiles) {
	assert(file.endsWith(".test.ts") && existsSync(new URL(`../${file}`, import.meta.url)), `Native unit selection must name an existing test file: ${file}`);
}
for (const file of [
	"src/shared/menu-commands.test.ts", "src/shared/cef-response-filter.test.ts",
	"src/shared/linux-ui-focus.test.ts", "src/shared/linux-desktop-wm-class.test.ts",
	"src/shared/linux-cef-lifecycle.test.ts", "src/shared/cef-find-session.test.ts",
	"src/sdks/main/__tests__/ffi-contract.test.ts", "src/sdks/main/__tests__/native-text-bitmap.test.ts",
	"src/sdks/main/proc/ffiCString.test.ts", "src/sdks/main/core/SocketEncryption.test.ts",
	"src/sdks/main/proc/navigationRules.test.ts", "src/sdks/main/proc/eventBridge.test.ts",
	"src/browser/hostSocketLimits.test.ts",
]) assert(nativeUnitFiles.includes(file), `Architecture units retain native execution and security boundary ${file}`);
assert(new Set(nativeUnitFiles).size === nativeUnitFiles.length, "Native unit selection must not execute a fixture twice");
assert(packageConfig.scripts["test:updater-lifecycle"] === "hutch build:release && node scripts/test-updater-lifecycle.mjs" &&
	packageConfig.scripts["test:updater-lifecycle:zig"] === "hutch build:release && node scripts/test-updater-lifecycle.mjs --backend=zig",
	"Standalone lifecycles each build their own fresh devkit outside the VM plan");
assert(packageConfig.scripts["test:updater-lifecycle:zig-install-uninstall"] ===
	"hutch build:release && node scripts/test-updater-lifecycle.mjs --backend=zig --focus=install-uninstall",
	"Secondary Windows Zig smoke builds a fresh native devkit before install/start/uninstall");
console.log("Electrobun release VM coverage policy passed");
