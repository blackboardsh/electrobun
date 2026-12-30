export type ClipboardChange = {
	sequence: number;
	formats: readonly ("text" | "html" | "image" | "files")[];
};

type Listener = (event: ClipboardChange) => void;
const formats = ["text", "html", "image", "files"] as const;

// Native reads compare a generation and fetch only the advertised formats
// when it changes. No contents or hashes cross the boundary.
export function createClipboardWatch(read: (snapshot: Uint32Array | null) => boolean) {
	const listeners = new Set<Listener>();
	let timer: ReturnType<typeof setInterval> | undefined;
	const snapshot = new Uint32Array(3);

	function poll() {
		const last = snapshot[0];
		if (!listeners.size || !read(snapshot) || snapshot[0] === last) return;
		const event = Object.freeze({
			sequence: snapshot[0]!,
			formats: Object.freeze(formats.filter((_, i) => snapshot[1]! & (1 << i))),
		});
		for (const listener of [...listeners]) {
			if (!listeners.has(listener)) continue;
			try { listener(event); }
			catch (error) { console.error("Clipboard change handler failed", error); }
		}
	}

	function stop() {
		listeners.clear();
		if (timer !== undefined) {
			clearInterval(timer);
			timer = undefined;
			read(null);
		}
	}

	function subscribe(callback: Listener) {
		if (!listeners.size) {
			snapshot[2] = 1; // baseline without requesting any formats
			if (!read(snapshot)) throw new Error("Clipboard observation unavailable");
			snapshot[2] = 0;
			timer = setInterval(poll, 200);
		}
		const listener: Listener = event => callback(event);
		listeners.add(listener);
		return () => {
			if (listeners.delete(listener) && !listeners.size) stop();
		};
	}
	return { subscribe, stop };
}
