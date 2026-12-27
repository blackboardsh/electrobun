/** System preferences, independent of application theme overrides.
 * A null field means the platform cannot report that preference. */
export type SystemAppearanceSnapshot = Readonly<{
	colorScheme: "light" | "dark" | null;
	/** Unsigned sRGB 0xRRGGBBAA with straight alpha. */
	accentRGBA: number | null;
	highContrast: boolean | null;
	reducedMotion: boolean | null;
}>;

type Listener = (appearance: SystemAppearanceSnapshot) => void;
type Callback = (available: number, flags: number, accent: number) => void;
type Read = (available: Uint32Array, flags: Uint32Array, accent: Uint32Array) => number | undefined;
type SetHandler = (handler: Callback | null) => number | undefined;

function snapshot(available: number, flags: number, accent: number): SystemAppearanceSnapshot {
	return Object.freeze({
		colorScheme: available & 1 ? (flags & 1 ? "dark" : "light") : null,
		accentRGBA: available & 2 ? accent >>> 0 : null,
		highContrast: available & 4 ? !!(flags & 4) : null,
		reducedMotion: available & 8 ? !!(flags & 8) : null,
	});
}

export function createSystemAppearance(read: Read, setHandler: SetHandler) {
	const listeners = new Set<Listener>();
	let closed = false;
	let attached = false;
	let reattached = false;
	let last: SystemAppearanceSnapshot | null = null;

	function get(): SystemAppearanceSnapshot | null {
		if (closed) return null;
		const available = new Uint32Array(1), flags = new Uint32Array(1), accent = new Uint32Array(1);
		if (read(available, flags, accent) !== 0) return null;
		return snapshot(available[0]!, flags[0]!, accent[0]!);
	}

	function changed(available: number, flags: number, accent: number) {
		if (!listeners.size) return;
		const recipients = [...listeners];
		queueMicrotask(() => {
			if (!recipients.some(entry => listeners.has(entry))) return;
			// A threadsafe trampoline can still have queued calls from a previous
			// registration. After a reattach, treat each wake as invalidation and
			// only deliver the latest distinct value from the current subscription.
			const next = reattached ? get() : snapshot(available, flags, accent);
			if (!next) return;
			if (reattached && last && next.colorScheme === last.colorScheme &&
				next.accentRGBA === last.accentRGBA && next.highContrast === last.highContrast &&
				next.reducedMotion === last.reducedMotion) return;
			last = next;
			for (const entry of recipients) {
				if (listeners.has(entry)) entry(next);
			}
		});
	}

	function onChange(listener: Listener): (() => void) | null {
		if (closed) return null;
		if (typeof listener !== "function") throw new TypeError("Expected an appearance listener");
		if (!listeners.size) {
			if (setHandler(changed) !== 0) return null;
			attached = true;
			if (reattached) last = get();
		}
		const entry: Listener = value => listener(value);
		listeners.add(entry);
		return () => {
			if (!listeners.delete(entry) || listeners.size) return;
			reattached = true;
			last = null;
			detach();
		};
	}

	function detach() {
		// A failed native detach leaves the observer installed. Suppress JS
		// dispatch immediately and retry at shutdown.
		if (attached && setHandler(null) === 0) attached = false;
	}

	function stop() {
		closed = true;
		listeners.clear();
		detach();
	}

	return { get, onChange, stop };
}
