/** Bun supplies the runtime and worker entrypoint. Preserve the complete
 * application tail, including empty arguments and the -- separator. */
export function startAppWorker(entrypoint: string) {
	return new Worker(entrypoint, { argv: process.argv.slice(2) });
}
