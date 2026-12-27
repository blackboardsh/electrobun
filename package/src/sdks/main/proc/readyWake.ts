// An off-thread Bun JSCallback must not materialize uint64 BigInts. Core only
// signals readiness here. Re-check live tokens on the owning thread, after any
// synchronous native start has returned and registered its token.
export function createReadyWake(drain: () => void) {
	let queued = false;
	return () => {
		if (queued) return;
		queued = true;
		queueMicrotask(() => {
			queued = false;
			drain();
		});
	};
}
