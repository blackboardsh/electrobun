import { spawn, spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import { isAbsolute, join, resolve } from "node:path";
import { prepareLocalStack } from "./local-stack.js";
import { selectHutchBinary } from "./hutch-launcher.mjs";

export type DevCommand = {
	label: string;
	command: string;
	args: string[];
	cwd: string;
	env?: NodeJS.ProcessEnv;
};

type CreateDevCommandsOptions = {
	hutchBinary: string;
	packageDir: string;
	kitchenDir: string;
	platform: string;
	comSpec?: string;
	devArgs?: string[];
	skipPackageBuild?: boolean;
};

export function createDevCommands({
	hutchBinary,
	packageDir,
	kitchenDir,
	platform,
	comSpec = "cmd.exe",
	devArgs = [],
	skipPackageBuild = false,
}: CreateDevCommandsOptions): DevCommand[] {
	const installCommand: DevCommand =
		platform === "win32"
			? {
					label: "Install Kitchen dependencies",
					command: comSpec,
					args: ["/D", "/S", "/C", "npm.cmd", "install"],
					cwd: kitchenDir,
				}
			: {
					label: "Install Kitchen dependencies",
					command: "npm",
					args: ["install"],
					cwd: kitchenDir,
				};

	const commands: DevCommand[] = [];
	if (!skipPackageBuild) {
		commands.push({
			label: "Build Electrobun package",
			command: hutchBinary,
			args: [join(packageDir, "build.ts")],
			cwd: packageDir,
		});
	}
	commands.push(
		installCommand,
		{
			label: "Launch Kitchen development app",
			command: hutchBinary,
			args: ["electrobun", "dev", ...devArgs],
			cwd: kitchenDir,
			env: {
				HUTCH_ELECTROBUN_DEVKIT_ROOT: join(packageDir, "dist"),
			},
		},
	);
	return commands;
}

function isAbsoluteExecutablePath(value: string) {
	return isAbsolute(value) || /^[A-Za-z]:[\\/]/.test(value) || /^\\\\/.test(value);
}

export function resolveHutchBinary(
	packageDir: string,
	configuredBinary = process.env.HUTCH_BINARY,
	launcherPath = process.env.HUTCH_LAUNCHER_PATH,
) {
	if (!configuredBinary && !launcherPath) return "hutch";
	const selectedBinary = selectHutchBinary({
		HUTCH_BINARY: configuredBinary,
		HUTCH_LAUNCHER_PATH: launcherPath,
	});
	const candidate = isAbsoluteExecutablePath(selectedBinary)
		? selectedBinary
		: resolve(packageDir, selectedBinary);
	if (!existsSync(candidate)) {
		const source = configuredBinary ? "HUTCH_BINARY" : "HUTCH_LAUNCHER_PATH";
		throw new Error(`${source} points to a missing executable: ${candidate}`);
	}
	return candidate;
}

function formatCommand(command: DevCommand) {
	return [command.command, ...command.args].map((value) => JSON.stringify(value)).join(" ");
}

function formatExitStatus(status: number | null) {
	const value = status ?? 1;
	return process.platform === "win32"
		? `0x${(value >>> 0).toString(16).padStart(8, "0").toUpperCase()}`
		: String(value);
}

function commandEnvironment(overrides?: NodeJS.ProcessEnv): NodeJS.ProcessEnv {
	// An undefined override removes an inherited selector. An empty string is
	// still present to native getenv callers and must retain its distinct meaning.
	return Object.fromEntries(Object.entries({ ...process.env, ...overrides })
		.filter(([, value]) => value !== undefined));
}

export function runCommand(command: DevCommand): void {
	console.log(`[dev] ${command.label}...`);
	const result = spawnSync(command.command, command.args, {
		cwd: command.cwd,
		env: commandEnvironment(command.env),
		stdio: "inherit",
	});

	if (result.error) {
		throw new Error(
			`[dev] Failed to start ${formatCommand(command)} in ${command.cwd}: ${result.error.message}`,
		);
	}
	if (result.status !== 0) {
		const failure = new Error(
			`[dev] ${command.label} failed with ${result.signal ? `signal ${result.signal}` : `exit status ${formatExitStatus(result.status)}`}\n` +
				`Command: ${formatCommand(command)}\n` +
				`Working directory: ${command.cwd}`,
		) as Error & { status?: number | null };
		failure.status = result.status;
		throw failure;
	}
}

function signalExitStatus(signal: NodeJS.Signals): number {
	if (signal === "SIGINT") return 130;
	if (signal === "SIGTERM") return 143;
	return 1;
}

export const windowsTaskkill = join(process.env.SystemRoot || "C:\\Windows", "System32", "taskkill.exe");

export async function runCommandWithSignalForwarding(
	command: DevCommand,
	options: {
		onOutput?: (stream: "stdout" | "stderr", chunk: Buffer) => void;
		stopWindowsTree?: boolean;
	} = {},
): Promise<void> {
	console.log(`[dev] ${command.label}...`);
	const child = spawn(command.command, command.args, {
		cwd: command.cwd,
		env: commandEnvironment(command.env),
		stdio: options.onOutput ? ["inherit", "pipe", "pipe"] : "inherit",
	});
	const stop = (signal?: NodeJS.Signals) => {
		if (child.exitCode !== null || child.signalCode !== null) return;
		// A concurrent check may still have a compiler or an app holding
		// the capture pipes. Target this live child's tree only.
		if (options.stopWindowsTree && process.platform === "win32" && child.pid) {
			const result = spawnSync(windowsTaskkill, ["/PID", String(child.pid), "/T", "/F"], {
				stdio: "ignore", timeout: 10_000, windowsHide: true,
			});
			if (result.status === 0) return;
			console.error(`[dev] Could not stop ${command.label} descendants, terminating the direct child`);
		}
		child.kill(signal);
	};
	let outputError: Error | null = null;
	if (options.onOutput) {
		for (const stream of ["stdout", "stderr"] as const) {
			child[stream]!.on("data", (chunk: Buffer) => {
				process[stream].write(chunk);
				if (outputError) return;
				try {
					options.onOutput!(stream, chunk);
				} catch (error) {
					outputError = error instanceof Error ? error : new Error(String(error));
					stop("SIGKILL");
				}
			});
		}
	}
	let interruptedBy: NodeJS.Signals | null = null;
	const forwardSignal = (signal: NodeJS.Signals) => {
		if (interruptedBy) return;
		interruptedBy = signal;
		stop(process.platform === "win32" ? undefined : signal);
	};
	const onSigint = () => forwardSignal("SIGINT");
	const onSigterm = () => forwardSignal("SIGTERM");
	process.on("SIGINT", onSigint);
	process.on("SIGTERM", onSigterm);

	const result = await new Promise<{
		status: number | null;
		signal: NodeJS.Signals | null;
		error: Error | null;
	}>((resolveResult) => {
		let settled = false;
		const settle = (
			status: number | null,
			signal: NodeJS.Signals | null,
			error: Error | null,
		) => {
			if (settled) return;
			settled = true;
			resolveResult({ status, signal, error });
		};
		child.once("error", (error) => settle(null, null, error));
		child.once("close", (status, signal) => settle(status, signal, null));
	}).finally(() => {
		process.off("SIGINT", onSigint);
		process.off("SIGTERM", onSigterm);
	});

	if (result.error) {
		const failure = new Error(
			`[dev] Failed to start ${formatCommand(command)} in ${command.cwd}: ${result.error.message}`,
			{ cause: result.error },
		) as Error & { code?: string };
		failure.code = (result.error as NodeJS.ErrnoException).code;
		throw failure;
	}
	if (interruptedBy) {
		const interruption = new Error(
			`[dev] ${command.label} interrupted by ${interruptedBy}`,
		) as Error & { status?: number; signal?: NodeJS.Signals };
		interruption.status = signalExitStatus(interruptedBy);
		interruption.signal = interruptedBy;
		throw interruption;
	}
	if (outputError) {
		throw new Error(`[dev] Could not record output for ${command.label}`, { cause: outputError });
	}
	if (result.status !== 0) {
		const failure = new Error(
			`[dev] ${command.label} failed with ${result.signal ? `signal ${result.signal}` : `exit status ${formatExitStatus(result.status)}`}\n` +
				`Command: ${formatCommand(command)}\n` +
				`Working directory: ${command.cwd}`,
		) as Error & { status?: number | null; signal?: NodeJS.Signals | null };
		failure.status = result.status;
		failure.signal = result.signal;
		throw failure;
	}
}

export function parseDevArgs(args: string[]) {
	return {
		local: args.includes("--local"),
		devArgs: args.filter((arg) => arg !== "--local"),
	};
}

function main() {
	const packageDir = resolve(import.meta.dirname, "..");
	const kitchenDir = resolve(packageDir, "..", "kitchen");
	const parsedArgs = parseDevArgs(process.argv.slice(2));
	if (parsedArgs.local) {
		prepareLocalStack(packageDir);
	}
	const hutchBinary = resolveHutchBinary(packageDir);
	const comSpec =
		process.env["ComSpec"] ??
		join(process.env["SystemRoot"] ?? "C:\\Windows", "System32", "cmd.exe");
	const commands = createDevCommands({
		hutchBinary,
		packageDir,
		kitchenDir,
		platform: process.platform,
		comSpec,
		devArgs: parsedArgs.devArgs,
		skipPackageBuild: parsedArgs.local,
	});

	console.log(`[dev] Hutch: ${hutchBinary}`);
	for (const command of commands) {
		runCommand(command);
	}
}

if (import.meta.main) {
	try {
		main();
	} catch (error) {
		console.error(error instanceof Error ? error.message : String(error));
		const status = (error as { status?: number | null })?.status;
		process.exit(typeof status === "number" && Number.isInteger(status) ? status : 1);
	}
}
