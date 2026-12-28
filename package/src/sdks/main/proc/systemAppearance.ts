import { createSystemObserver } from "./systemObserver";

/** System preferences, independent of application theme overrides.
 * A null field means the platform cannot report that preference. */
export type SystemAppearanceSnapshot = Readonly<{
	colorScheme: "light" | "dark" | null;
	/** Unsigned sRGB 0xRRGGBBAA with straight alpha. */
	accentRGBA: number | null;
	highContrast: boolean | null;
	reducedMotion: boolean | null;
}>;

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
	let reattached = false;
	let last: SystemAppearanceSnapshot | null = null;

	function get(): SystemAppearanceSnapshot | null {
		if (observer.closed) return null;
		const available = new Uint32Array(1), flags = new Uint32Array(1), accent = new Uint32Array(1);
		if (read(available, flags, accent) !== 0) return null;
		return snapshot(available[0]!, flags[0]!, accent[0]!);
	}

	// A threadsafe trampoline can still have queued calls from a previous
	// registration. After a reattach, deliver only distinct current values.
	const observer = createSystemObserver(setHandler, (available, flags, accent): SystemAppearanceSnapshot | null => {
		if (!reattached) return snapshot(available, flags, accent);
		const next = get();
		if (!next || (last && next.colorScheme === last.colorScheme &&
			next.accentRGBA === last.accentRGBA && next.highContrast === last.highContrast &&
			next.reducedMotion === last.reducedMotion)) return null;
		last = next;
		return next;
	}, () => {
		reattached = true;
		last = get();
	});

	return { get, onChange: observer.subscribe, stop: observer.stop };
}
