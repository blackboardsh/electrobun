/** Bun supplies the runtime and worker entrypoint. Preserve the complete
 * application tail, including empty arguments and the -- separator. */
export function startAppWorker(entrypoint: string) {
	return new Worker(entrypoint, { argv: process.argv.slice(2) });
}

/** A standalone Bun host reports "bun" and a virtual script in argv.
 * After setting LD_PRELOAD, restart the physical binary with just the app args. */
export function preloadCommand(standalone: boolean, execPath: string, argv: string[], execArgv: string[] = []) {
	return standalone
		? { executable: execPath, args: argv.slice(2) }
		: { executable: argv[0]!, args: [...execArgv, ...argv.slice(1)] };
}
