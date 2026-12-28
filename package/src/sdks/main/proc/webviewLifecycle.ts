/** Native main-document transitions only. Sequence gaps indicate lost observations. */
export type WebviewLifecycleEvent = Readonly<{
	webviewId: number;
	sequence: number;
	navigationId: number;
	documentEpoch: number;
	phase: "started" | "redirected" | "committed" | "finished" | "failed" |
		"blocked" | "renderer-gone" | "cancelled" | "destroyed";
	url: string;
	code: number;
	reason: string;
}>;

export type WebviewLifecycleHandler = (event: WebviewLifecycleEvent) => void;

/** Latest native main-document observation. A provisional URL never replaces the last commit. */
export type WebviewLifecycleState = Readonly<{
	webviewId: number;
	sequence: number;
	navigationId: number;
	documentEpoch: number;
	loading: boolean;
	rendererGone: boolean;
	committedURL: string;
}>;

// Older Bun FFI implementations can crash on concurrent threadsafe callback
// delivery. Cottontail provides its own implementation and a Bun version shim.
export function supportsLifecycleWake(versions: { bun?: string; cottontail?: string }) {
	if (typeof versions.cottontail === "string") return true;
	const [major = 0, minor = 0, patch = 0] = (versions.bun ?? "").split(".").map(Number);
	return major > 1 || (major === 1 && (minor > 4 || (minor === 4 && patch >= 4)));
}

type Wake = (id: number) => void;
type ReadRecord = (id: number, dst: Uint8Array, capacity: number, used: Uint32Array) => number;
type Source = {
	read: ReadRecord;
	readState?: ReadRecord;
	detach: () => void;
};

// Never use the webview message bridge or event emitter for this stream.
// They can carry page-provided data. A native wake only identifies a queue.
export function webviewLifecycleObserver(attach: (wake: Wake) => Source | undefined) {
	const listeners = new Set<WebviewLifecycleHandler>();
	const pending = new Set<number>();
	let source: Source | undefined;
	let stopped = false;
	let bytes: Uint8Array | undefined;
	const used = new Uint32Array(1);
	const decoder = new TextDecoder();

	function getState(id: number): WebviewLifecycleState | null {
		const read = source?.readState;
		if (!read || !Number.isInteger(id) || id <= 0 || id > 0xffffffff) return null;
		// Listeners are called only after decoding their event. A snapshot
		// inside a listener can therefore reuse the same scratch buffer.
		const dst = bytes ??= new Uint8Array(32768);
		used[0] = 0;
		if (read(id, dst, dst.length, used) !== 0) return null;
		const n = used[0]!;
		if (!n || n > dst.length) return null;
		let value: WebviewLifecycleState;
		try {
			value = JSON.parse(decoder.decode(dst.subarray(0, n)));
		} catch {
			return null;
		}
		if (value?.webviewId !== id ||
			!Number.isSafeInteger(value.sequence) || value.sequence <= 0 ||
			!Number.isSafeInteger(value.documentEpoch) || value.documentEpoch < 0 ||
			!Number.isSafeInteger(value.navigationId) || value.navigationId < 0 ||
			value.loading !== (value.navigationId !== 0) ||
			typeof value.rendererGone !== "boolean" || (value.rendererGone && value.loading) ||
			typeof value.committedURL !== "string") return null;
		return Object.freeze(value);
	}

	function schedule(id: number) {
		if (!listeners.size || pending.has(id)) return;
		pending.add(id);
		queueMicrotask(() => {
			if (!pending.delete(id) || !source) return;
			drain(source, id);
		});
	}

	function drain(active: Source, id: number) {
		// Core caps serialized events at 32 KiB. No probe/consume race even
		// when overflow evicts a record between a wake and the first read.
		const dst = bytes ??= new Uint8Array(32768);
		for (let i = 0; i < 32 && source === active; i++) {
			const status = active.read(id, dst, dst.length, used);
			if (status !== 0) return; // empty, destroyed or shutting down
			const n = used[0]!;
			if (!n || n > dst.length) return;
			const event: WebviewLifecycleEvent = Object.freeze(JSON.parse(decoder.decode(dst.subarray(0, n))));
			if (event.webviewId !== id) continue;
			for (const listener of [...listeners]) {
				if (listeners.has(listener)) listener(event);
			}
		}
		// One full per-view queue per turn. A continuously navigating view
		// must not starve other views while the native producer refills it.
		if (source === active) setImmediate(() => {
			if (source === active) schedule(id);
		});
	}

	function detach() {
		const previous = source;
		source = undefined;
		pending.clear();
		bytes = undefined;
		previous?.detach();
	}

	return {
		schedule,
		getState,
		subscribe(handler: WebviewLifecycleHandler) {
			if (stopped) return null;
			if (typeof handler !== "function") throw new TypeError("Expected a lifecycle handler");
			// A synchronous wake during attachment must see this registration.
			const listener: WebviewLifecycleHandler = event => handler(event);
			listeners.add(listener);
			if (!source) {
				try {
					source = attach(schedule);
				} finally {
					if (!source) listeners.delete(listener);
				}
				if (!source) return null;
			}
			return () => {
				if (listeners.delete(listener) && !listeners.size) detach();
			};
		},
		stop() {
			stopped = true;
			listeners.clear();
			detach();
		},
	};
}
