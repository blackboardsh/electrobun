import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import {
	copyFileSync,
	cpSync,
	existsSync,
	mkdirSync,
	mkdtempSync,
	readdirSync,
	renameSync,
	rmSync,
	statSync,
	symlinkSync,
	writeFileSync,
} from "node:fs";
import { availableParallelism } from "node:os";
import { dirname, join, resolve } from "node:path";
import type { Readable, Writable } from "node:stream";
import { selectHutchBinary } from "../../package/scripts/hutch-launcher.mjs";
import { captureKitchenHangDiagnostics } from "./kitchen-hang-diagnostics";
import { createFullscreenPhaseWatcher } from "./kitchen-fullscreen-watch";
import {
	createKitchenMatrix,
	KITCHEN_MAIN_PROCESSES,
	KITCHEN_RENDERERS,
	kitchenVariantEnvironment,
	kitchenVariantKey,
	type KitchenMainProcess,
	type KitchenRenderer,
	type KitchenVariant,
} from "./kitchen-matrix-plan";

export type KitchenMatrixOptions = {
	full: boolean;
	buildOnly: boolean;
	launchOnly: boolean;
	list: boolean;
	help: boolean;
	jobs: number;
	launchTimeoutSeconds: number | null;
	selectedVariants: KitchenVariant[] | null;
};

const activeChildren = new Map<ChildProcess, boolean>();
const workspaceExcludedEntries = new Set([
	".hutch",
	".cottontail-tmp",
	"artifacts",
	"build",
]);
const workspaceSharedDirectoryEntries = new Set(["node_modules", "vendors"]);

export function kitchenWorkspaceCopyOptions(
	platform = process.platform,
): Parameters<typeof cpSync>[2] {
	// Older Cottontail releases used rounded NTFS directory IDs in the
	// dereferencing fallback. Shared link-bearing entries are handled separately,
	// so retain native tree copying here and avoid false ELOOP failures.
	return platform === "win32"
		? { recursive: true }
		: { recursive: true, dereference: true };
}

export type KitchenVariantWorkspace = {
	root: string;
	buildOutput: string;
	artifactOutput: string;
	publishedBuildOutput: string;
	publishedArtifactOutput: string;
};

export function createKitchenMatrixRunRoot(kitchenRoot: string): string {
	const scratchRoot = join(kitchenRoot, ".cottontail-tmp", "kitchen-matrix");
	mkdirSync(scratchRoot, { recursive: true });
	return mkdtempSync(join(scratchRoot, `${process.pid}-`));
}

function mirrorWorkspaceEntry(
	entryName: string,
	source: string,
	destination: string,
): void {
	const stat = statSync(source);
	if (stat.isDirectory()) {
		if (workspaceSharedDirectoryEntries.has(entryName)) {
			symlinkSync(
				source,
				destination,
				process.platform === "win32" ? "junction" : "dir",
			);
		} else {
			cpSync(source, destination, kitchenWorkspaceCopyOptions());
		}
		return;
	}
	if (stat.isFile()) copyFileSync(source, destination);
}

export function prepareKitchenVariantWorkspace(
	kitchenRoot: string,
	runRoot: string,
	variant: KitchenVariant,
): KitchenVariantWorkspace {
	const key = kitchenVariantKey(variant);
	const root = join(runRoot, key);
	rmSync(root, { recursive: true, force: true });
	mkdirSync(root, { recursive: true });

	for (const entry of readdirSync(kitchenRoot, { withFileTypes: true })) {
		if (workspaceExcludedEntries.has(entry.name)) continue;
		mirrorWorkspaceEntry(
			entry.name,
			join(kitchenRoot, entry.name),
			join(root, entry.name),
		);
	}

	return {
		root,
		buildOutput: join(root, "build", "matrix", key),
		artifactOutput: join(root, "artifacts", "matrix", key),
		publishedBuildOutput: join(kitchenRoot, "build", "matrix", key),
		publishedArtifactOutput: join(kitchenRoot, "artifacts", "matrix", key),
	};
}

function replacePublishedOutput(source: string, destination: string): void {
	mkdirSync(dirname(destination), { recursive: true });
	// Windows keeps just-terminated child processes' file handles for a brief
	// window after exit (CEF helpers, antivirus, indexer). `rmSync` with
	// `force: true` still surfaces those as `EACCES`/`EBUSY`, so retry with
	// backoff until the OS releases the handles.
	rmSyncWithWindowsRetries(destination);
	renameSync(source, destination);
}

const rmRetryWaiter = new Int32Array(new SharedArrayBuffer(4));

function rmSyncWithWindowsRetries(target: string): void {
	if (process.platform !== "win32") {
		rmSync(target, { recursive: true, force: true });
		return;
	}
	const retryableCodes = new Set(["EACCES", "EPERM", "EBUSY", "ENOTEMPTY"]);
	const maxAttempts = 25;
	for (let attempt = 0; attempt < maxAttempts; attempt += 1) {
		try {
			rmSync(target, { recursive: true, force: true });
			return;
		} catch (error) {
			const code = (error as NodeJS.ErrnoException | undefined)?.code ?? "";
			if (!retryableCodes.has(code) || attempt === maxAttempts - 1) throw error;
			// Defender / CEF helpers usually release handles within a few hundred
			// milliseconds; Atomics.wait blocks synchronously without spinning.
			const delayMs = Math.min(50 * (attempt + 1), 1000);
			Atomics.wait(rmRetryWaiter, 0, 0, delayMs);
		}
	}
}

export function publishKitchenVariantWorkspace(
	workspace: KitchenVariantWorkspace,
): void {
	if (!existsSync(workspace.buildOutput)) {
		throw new Error(
			`Matrix build completed without variant output: ${workspace.buildOutput}`,
		);
	}
	replacePublishedOutput(workspace.buildOutput, workspace.publishedBuildOutput);
	if (existsSync(workspace.artifactOutput)) {
		replacePublishedOutput(
			workspace.artifactOutput,
			workspace.publishedArtifactOutput,
		);
	}
}

function defaultJobCount(): number {
	return Math.max(1, Math.min(4, availableParallelism()));
}

function parseJobCount(value: string): number {
	const jobs = Number.parseInt(value, 10);
	if (!Number.isInteger(jobs) || jobs < 1) {
		throw new Error(`--jobs must be a positive integer, received ${JSON.stringify(value)}`);
	}
	return jobs;
}

function parseTimeoutSeconds(value: string): number {
	const seconds = Number.parseInt(value, 10);
	if (!Number.isInteger(seconds) || seconds < 1 || String(seconds) !== value.trim()) {
		throw new Error(`--timeout must be a positive number of seconds, received ${JSON.stringify(value)}`);
	}
	return seconds;
}

function parseSelectedVariants(value: string): KitchenVariant[] {
	const variants: KitchenVariant[] = [];
	const keys = new Set<string>();
	for (const item of value.split(",")) {
		const parts = item.trim().toLowerCase().split(":");
		if (parts.length !== 2 || !parts[0] || !parts[1]) {
			throw new Error(
				`--with entries must use <main>:<webview>, received ${JSON.stringify(item)}`,
			);
		}

		const mainProcess = KITCHEN_MAIN_PROCESSES.find(
			(candidate) => candidate === parts[0],
		) as KitchenMainProcess | undefined;
		if (!mainProcess) {
			throw new Error(`--with received an unsupported main process: ${JSON.stringify(parts[0])}`);
		}

		const rendererName = parts[1] === "system" ? "native" : parts[1];
		const renderer = KITCHEN_RENDERERS.find(
			(candidate) => candidate === rendererName,
		) as KitchenRenderer | undefined;
		if (!renderer) {
			throw new Error(`--with received an unsupported webview: ${JSON.stringify(parts[1])}`);
		}

		const variant = { mainProcess, renderer };
		const key = kitchenVariantKey(variant);
		if (!keys.has(key)) {
			keys.add(key);
			variants.push(variant);
		}
	}
	if (variants.length === 0) throw new Error("--with requires at least one variant");
	return variants;
}

export function parseKitchenMatrixArguments(
	args: string[],
	defaultJobs = defaultJobCount(),
): KitchenMatrixOptions {
	const options: KitchenMatrixOptions = {
		full: false,
		buildOnly: false,
		launchOnly: false,
		list: false,
		help: false,
		jobs: defaultJobs,
		launchTimeoutSeconds: null,
		selectedVariants: null,
	};

	for (let index = 0; index < args.length; index += 1) {
		const arg = args[index]!;
		if (arg === "--full") options.full = true;
		else if (arg === "--build-only") options.buildOnly = true;
		else if (arg === "--launch-only") options.launchOnly = true;
		else if (arg === "--list") options.list = true;
		else if (arg === "--help" || arg === "-h") options.help = true;
		else if (arg.startsWith("--with=")) {
			options.selectedVariants = parseSelectedVariants(arg.slice("--with=".length));
		} else if (arg === "--with") {
			const value = args[index + 1];
			if (!value) throw new Error("--with requires a value");
			options.selectedVariants = parseSelectedVariants(value);
			index += 1;
		} else if (arg.startsWith("--jobs=")) {
			options.jobs = parseJobCount(arg.slice("--jobs=".length));
		} else if (arg === "--jobs") {
			const value = args[index + 1];
			if (!value) throw new Error("--jobs requires a value");
			options.jobs = parseJobCount(value);
			index += 1;
		} else if (arg.startsWith("--timeout=")) {
			options.launchTimeoutSeconds = parseTimeoutSeconds(arg.slice("--timeout=".length));
		} else if (arg === "--timeout") {
			const value = args[index + 1];
			if (!value) throw new Error("--timeout requires a value");
			options.launchTimeoutSeconds = parseTimeoutSeconds(value);
			index += 1;
		} else {
			throw new Error(`Unknown matrix option: ${arg}`);
		}
	}

	if (options.buildOnly && options.launchOnly) {
		throw new Error("--build-only and --launch-only cannot be used together");
	}
	if (options.full && options.selectedVariants) {
		throw new Error("--full and --with cannot be used together");
	}
	return options;
}

function printHelp(): void {
	console.log(`Electrobun kitchen matrix

Usage: hutch scripts/kitchen-matrix.ts [options]

Options:
  --full          Build all 12 main-process x renderer variants
  --with LIST     Build exact variants (for example: go:system,rust:cef)
  --build-only    Build variants without launching them
  --launch-only   Launch existing variants without rebuilding
  --jobs N        Maximum concurrent builds (default: up to 4)
  --timeout SECS  Fail and kill any launched variant still running after SECS
                  (for AUTO_RUN; a deadlocked app otherwise never exits)
  --list          Print the selected variants and exit
  -h, --help      Show this help

The default matrix launches all six main-process backends with the system
renderer, plus Bun with CEF. Use --with for a focused pass or --full
after renderer-plumbing changes.`);
}

export function pipePrefixed(stream: Readable, prefix: string, target: Writable, observeLine?: (line: string) => void): void {
	let pending = "";
	stream.setEncoding("utf8");
	stream.on("data", (chunk: string) => {
		pending += chunk;
		for (;;) {
			const newline = pending.indexOf("\n");
			if (newline < 0) break;
			target.write(`${prefix}${pending.slice(0, newline + 1)}`);
			observeLine?.(pending.slice(0, newline));
			pending = pending.slice(newline + 1);
		}
	});
	stream.on("end", () => {
		if (pending) {
			target.write(`${prefix}${pending}\n`);
			observeLine?.(pending);
		}
	});
}

const LAUNCH_TIMEOUT_KILL_GRACE_MS = 5000;

async function runHutchForVariant(
	hutchBinary: string,
	workingRoot: string,
	variant: KitchenVariant,
	command: "build" | "run",
	timeoutSeconds: number | null = null,
): Promise<void> {
	const key = kitchenVariantKey(variant);
	const environment = kitchenVariantEnvironment(process.env, variant);
	let env = environment;
	// Source smoke also runs Kitchen from a standalone copy with no package
	// scripts beyond the launcher. Load the CI helper only for native builds.
	if (
		command === "build" && process.platform === "win32" && process.arch === "x64" &&
		environment["GITHUB_ACTIONS"] === "true" &&
		(variant.mainProcess === "rust" || variant.mainProcess === "go") &&
		existsSync(join(import.meta.dirname, "../../package/scripts/native-sdk-build-environment.mjs"))
	) {
		const { kitchenBuildEnvironment } = await import("../../package/scripts/native-sdk-build-environment.mjs");
		env = kitchenBuildEnvironment(environment);
		console.log(env === environment
			? `[${key}] Using Hutch's default compiler search`
			: `[${key}] Offering verified vendored ${variant.mainProcess} to Hutch`);
	}
	return new Promise((resolvePromise, rejectPromise) => {
		// A timed run is unattended, so it may leave the terminal's foreground
		// group; the isolated group lets the watchdog reap launcher, app, and
		// CEF helpers together.
		const isolatedProcessGroup =
			(command === "build" || timeoutSeconds !== null) &&
			process.platform !== "win32";
		const child = spawn(hutchBinary, ["electrobun", command], {
			cwd: workingRoot,
			env,
			stdio: ["ignore", "pipe", "pipe"],
			// Interactive runs must stay in the terminal's foreground process group
			// so Ctrl+C reaches the app even if an outer Hutch runner exits first.
			detached: isolatedProcessGroup,
			windowsHide: false,
		});
		activeChildren.set(child, isolatedProcessGroup);
		let capturedHostResources = false;
		const fullscreenWatcher = createFullscreenPhaseWatcher({
			enabled: command === "run" && timeoutSeconds !== null && process.platform === "darwin" &&
				process.env["ELECTROBUN_DEBUG_FULLSCREEN"] === "1",
			capture: async (phase) => {
				const includeHostResources = !capturedHostResources;
				capturedHostResources = true;
				const directory = await captureKitchenHangDiagnostics({
					pid: child.pid, key, mainProcess: variant.mainProcess, isolatedProcessGroup,
					captureMode: "phase", includeHostResources,
					// Keep phase/resource evidence while isolating the observer effect
					// of a tool that suspends the target to inspect its threads.
					sampleTarget: process.env["ELECTROBUN_SAMPLE_WINDOW_STALLS"] !== "0",
				});
				if (directory) {
					writeFileSync(join(directory, "phase.json"), JSON.stringify(phase, null, 2) + "\n");
					console.error(`[${key}] Window phase diagnostics (${phase.operation} stalled ${phase.stalledForMs}ms): ${directory}`);
				}
			},
			onError: (error) => console.error(`[${key}] Could not collect window phase diagnostics: ${error}`),
		});
		if (child.stdout) pipePrefixed(child.stdout, `[${key}] `, process.stdout);
		if (child.stderr) pipePrefixed(child.stderr, `[${key}] `, process.stderr, fullscreenWatcher.observeLine);

		let settled = false;
		let timedOut = false;
		let timeoutTimer: ReturnType<typeof setTimeout> | null = null;
		let killTimer: ReturnType<typeof setTimeout> | null = null;
		const clearTimers = () => {
			if (timeoutTimer) clearTimeout(timeoutTimer);
			if (killTimer) clearTimeout(killTimer);
		};
		if (timeoutSeconds !== null) {
			timeoutTimer = setTimeout(async () => {
				timedOut = true;
				console.error(
					`[${key}] still running after ${timeoutSeconds}s; stopping it (likely hung).`,
				);
				// Capture native stacks while the hang still exists. Each tool is
				// bounded, and this outer deadline keeps shutdown independent of
				// diagnostic failures. Never turn a timeout into a successful run.
				let diagnosticTimer: ReturnType<typeof setTimeout> | undefined;
				try {
					await Promise.race([
						captureKitchenHangDiagnostics({
							pid: child.pid, key, mainProcess: variant.mainProcess, isolatedProcessGroup,
						}).then((directory) => {
							if (directory) console.error(`[${key}] Hang diagnostics: ${directory}`);
						}),
						new Promise<void>((resolve) => {
							diagnosticTimer = setTimeout(resolve, 12000);
						}),
					]);
				} catch (error) {
					console.error(`[${key}] Could not collect hang diagnostics: ${error}`);
				} finally {
					clearTimeout(diagnosticTimer);
					if (!settled) {
						forceStopChildProcessTree(child, isolatedProcessGroup, "SIGTERM");
						killTimer = setTimeout(() => {
							forceStopChildProcessTree(child, isolatedProcessGroup, "SIGKILL");
						}, LAUNCH_TIMEOUT_KILL_GRACE_MS);
					}
				}
			}, timeoutSeconds * 1000);
		}
		const reject = async (error: Error) => {
			if (settled) return;
			settled = true;
			clearTimers();
			activeChildren.delete(child);
			await fullscreenWatcher.finish();
			rejectPromise(error);
		};

		child.on("error", (error) => {
			void reject(new Error(`${key}: failed to start Hutch: ${error.message}`));
		});
		child.on("close", async (code, signal) => {
			if (settled) return;
			// Closing the launcher and its pipes does not prove its descendants
			// exited. A GUI child can ignore TERM and close/inherit no pipes. Once
			// the timed-out leader is gone, finish terminating its owned group
			// before cancelling the escalation timer and forgetting the group.
			if (timedOut && isolatedProcessGroup) {
				forceStopChildProcessTree(child, true, "SIGKILL");
			}
			settled = true;
			clearTimers();
			activeChildren.delete(child);
			await fullscreenWatcher.finish();
			if (timedOut) {
				rejectPromise(
					new Error(`${key}: Hutch ${command} timed out after ${timeoutSeconds}s`),
				);
			} else if (code === 0) resolvePromise();
			else {
				rejectPromise(
					new Error(
						`${key}: Hutch ${command} exited with ${signal ? `signal ${signal}` : `code ${code ?? 1}`}`,
					),
				);
			}
		});
	});
}

async function runBuildPool(
	variants: KitchenVariant[],
	jobs: number,
	build: (variant: KitchenVariant) => Promise<void>,
): Promise<void> {
	let cursor = 0;
	const failures: Error[] = [];
	const workers = Array.from(
		{ length: Math.min(jobs, variants.length) },
		async () => {
			for (;;) {
				const index = cursor;
				cursor += 1;
				const variant = variants[index];
				if (!variant) return;
				try {
					await build(variant);
				} catch (error) {
					failures.push(error instanceof Error ? error : new Error(String(error)));
				}
			}
		},
	);
	await Promise.all(workers);
	if (failures.length > 0) {
		throw new Error(failures.map((failure) => failure.message).join("\n"));
	}
}

type KillableChildProcess = Pick<
	ChildProcess,
	"pid" | "exitCode" | "signalCode" | "kill"
>;

export function stopChildProcessTree(
	child: KillableChildProcess,
	isolatedProcessGroup: boolean,
	signal: NodeJS.Signals = "SIGTERM",
	platform = process.platform,
	killProcess: typeof process.kill = process.kill,
): void {
	if (child.exitCode !== null || child.signalCode !== null) return;
	if (isolatedProcessGroup && platform !== "win32" && child.pid) {
		try {
			killProcess(-child.pid, signal);
			return;
		} catch (error) {
			if ((error as NodeJS.ErrnoException).code === "ESRCH") return;
		}
	}
	child.kill(platform === "win32" ? undefined : signal);
}

// Unlike stopChildProcessTree, also reaps the tree on Windows and when the
// direct child already exited but left its process group running.
function forceStopChildProcessTree(
	child: ChildProcess,
	isolatedProcessGroup: boolean,
	signal: NodeJS.Signals,
): void {
	if (process.platform === "win32") {
		if (child.pid) {
			spawnSync("taskkill", ["/PID", String(child.pid), "/T", "/F"], {
				stdio: "ignore",
				windowsHide: true,
			});
		}
		return;
	}
	if (isolatedProcessGroup && child.pid) {
		try {
			process.kill(-child.pid, signal);
		} catch {}
		return;
	}
	stopChildProcessTree(child, false, signal);
}

function stopChildren(signal: NodeJS.Signals = "SIGTERM"): void {
	for (const [child, isolatedProcessGroup] of activeChildren) {
		stopChildProcessTree(child, isolatedProcessGroup, signal);
	}
}

function interruptedExitStatus(signal: NodeJS.Signals): number {
	if (signal === "SIGINT") return 130;
	if (signal === "SIGTERM") return 143;
	return 1;
}

export async function runKitchenMatrix(args: string[]): Promise<void> {
	const options = parseKitchenMatrixArguments(args);
	if (options.help) {
		printHelp();
		return;
	}

	const variants = createKitchenMatrix(
		options.full,
		options.selectedVariants ?? undefined,
	);
	console.log(
		`Kitchen matrix (${options.selectedVariants ? "selected" : options.full ? "full" : "reduced"}, ${variants.length} variants):`,
	);
	for (const variant of variants) console.log(`  ${kitchenVariantKey(variant)}`);
	if (options.list) return;

	const kitchenRoot = resolve(import.meta.dirname, "..");
	const hutchBinary = selectHutchBinary();
	let interruptedBy: NodeJS.Signals | null = null;
	const interrupt = (signal: NodeJS.Signals) => {
		if (interruptedBy) return;
		interruptedBy = signal;
		// App runtimes use SIGTERM for their graceful quit path. Preserve the
		// original signal only for the matrix runner's eventual exit status.
		stopChildren("SIGTERM");
	};
	const onSigint = () => interrupt("SIGINT");
	const onSigterm = () => interrupt("SIGTERM");
	process.on("SIGINT", onSigint);
	process.on("SIGTERM", onSigterm);
	let matrixRunRoot: string | null = null;

	try {
		if (!options.launchOnly) {
			const runRoot = createKitchenMatrixRunRoot(kitchenRoot);
			matrixRunRoot = runRoot;
			const workspaces = new Map(
				variants.map((variant) => [
					kitchenVariantKey(variant),
					prepareKitchenVariantWorkspace(kitchenRoot, runRoot, variant),
				]),
			);
			console.log(`Building with up to ${options.jobs} concurrent jobs...`);
			await runBuildPool(variants, options.jobs, async (variant) => {
				const key = kitchenVariantKey(variant);
				const workspace = workspaces.get(key);
				if (!workspace) throw new Error(`${key}: matrix workspace was not prepared`);
				await runHutchForVariant(
					hutchBinary,
					workspace.root,
					variant,
					"build",
				);
				publishKitchenVariantWorkspace(workspace);
			});
			rmSync(matrixRunRoot, { recursive: true, force: true });
			matrixRunRoot = null;
			console.log("Kitchen matrix build complete.");
		}

		if (options.buildOnly) return;
		console.log(`Launching ${variants.length} kitchen variants. Close each app as it passes.`);
		const results = await Promise.all(
			variants.map(async (variant) => {
				try {
					await runHutchForVariant(
						hutchBinary,
						kitchenRoot,
						variant,
						"run",
						options.launchTimeoutSeconds,
					);
					return null;
				} catch (error) {
					return error instanceof Error ? error : new Error(String(error));
				}
			}),
		);
		const failures = results.filter((result): result is Error => result !== null);
		if (failures.length > 0) {
			throw new Error(failures.map((failure) => failure.message).join("\n"));
		}
		console.log("All kitchen variants closed successfully.");
	} catch (error) {
		if (!interruptedBy) throw error;
	} finally {
		process.off("SIGINT", onSigint);
		process.off("SIGTERM", onSigterm);
		stopChildren();
		if (matrixRunRoot) rmSync(matrixRunRoot, { recursive: true, force: true });
	}

	if (interruptedBy) {
		const interruption = new Error(
			`Kitchen matrix interrupted by ${interruptedBy}`,
		) as Error & { status?: number };
		interruption.status = interruptedExitStatus(interruptedBy);
		throw interruption;
	}
}

if (import.meta.main) {
	runKitchenMatrix(process.argv.slice(2)).catch((error) => {
		console.error(error instanceof Error ? error.message : String(error));
		const status = (error as { status?: number | null })?.status;
		process.exitCode =
			typeof status === "number" && Number.isInteger(status) ? status : 1;
	});
}
