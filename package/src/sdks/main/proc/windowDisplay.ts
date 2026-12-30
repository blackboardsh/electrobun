import { statuses } from "./coreStatus";
import type { Display, Rectangle } from "./native";

export type WindowContentLimits = {
	minWidth?: number;
	minHeight?: number;
	maxWidth?: number;
	maxHeight?: number;
};

export class DesktopError extends Error {
	constructor(readonly status: Exclude<typeof statuses[number], "ok">) {
		super(`Desktop operation failed (${status})`);
		this.name = "DesktopError";
	}
}

export function check(code: number | undefined) {
	const status = code === undefined ? "unavailable" : statuses[code];
	if (status !== "ok") throw new DesktopError(status ?? "failed");
}

type Controls = {
	electrobunSetWindowContentLimits(id: number, minW: number, minH: number, maxW: number, maxH: number): number;
	electrobunSetWindowResizable(id: number, enabled: boolean): number;
	electrobunSetWindowParent(child: number, parent: number, modal: boolean): number;
};

export function createWindowControls(resolve: () => Controls | undefined) {
	return {
		setContentLimits(id: number, limits: WindowContentLimits) {
			const { minWidth = 0, minHeight = 0, maxWidth = 0, maxHeight = 0 } = limits;
			check(resolve()?.electrobunSetWindowContentLimits(id, minWidth, minHeight, maxWidth, maxHeight));
		},
		setResizable(id: number, enabled: boolean) {
			check(resolve()?.electrobunSetWindowResizable(id, enabled));
		},
		setParent(id: number, parent: { readonly id: number } | null, modal: boolean) {
			// Never let FFI truncate a bad parent ID into the detach sentinel.
			if (parent !== null && (!Number.isInteger(parent.id) || parent.id <= 0 || parent.id > 0xffffffff)) {
				throw new DesktopError("invalid_handle");
			}
			check(resolve()?.electrobunSetWindowParent(id, parent === null ? 0 : parent.id, modal));
		},
	};
}

type CopyDisplay = (primary: number, bytes: Uint8Array, capacity: number, length: Uint32Array) => number;

// Preserve getter fallbacks on older Core/wrapper pairs. New Core copies
// exactly the reported UTF-8 bytes and releases its wrapper string before
// returning, including on short reads and malformed JSON.
export function displaySnapshot(copy: CopyDisplay | undefined, primary: boolean, legacy: () => string | undefined): unknown {
	try {
		if (copy) {
			const length = new Uint32Array(1);
			let bytes = new Uint8Array(4096);
			for (let attempt = 0; attempt < 4; attempt++) {
				const status = copy(primary ? 1 : 0, bytes, bytes.length, length);
				if (status === 1) return JSON.parse(legacy() ?? "null");
				const size = length[0]!;
				if (status === 0 && size && size <= bytes.length) {
					return JSON.parse(new TextDecoder().decode(bytes.subarray(0, size)));
				}
				if (status !== 7 || size <= bytes.length || size > 1 << 20) return null;
				bytes = new Uint8Array(size);
			}
			return null;
		}
		return JSON.parse(legacy() ?? "null");
	} catch {
		return null;
	}
}

function packDisplay(data: Float64Array, i: number, { bounds, scaleFactor, isPrimary }: Display) {
	data[i] = bounds.x;
	data[i + 1] = bounds.y;
	data[i + 2] = bounds.width;
	data[i + 3] = bounds.height;
	data[i + 4] = scaleFactor;
	data[i + 5] = isPrimary ? 1 : 0;
}

function packRect({ x, y, width, height }: Rectangle) {
	return new Float64Array([x, y, width, height]);
}

type Best = (displays: Float64Array, count: number, rect: Float64Array, index: Uint32Array) => number;
type Convert = (display: Float64Array, input: Float64Array, output: Float64Array) => number;

export function bestDisplay(best: Best | undefined, rect: Rectangle, displays: readonly Display[]): Display | null {
	if (!displays.length) return null;
	const data = new Float64Array(displays.length * 6);
	displays.forEach((display, i) => packDisplay(data, i * 6, display));
	const index = new Uint32Array(1);
	check(best?.(data, displays.length, packRect(rect), index));
	const display = displays[index[0]!];
	if (!display) throw new DesktopError("failed");
	return display;
}

export function convertRect(convert: Convert | undefined, display: Display, rect: Rectangle): Rectangle {
	const data = new Float64Array(6);
	packDisplay(data, 0, display);
	const output = new Float64Array(4);
	check(convert?.(data, packRect(rect), output));
	return { x: output[0]!, y: output[1]!, width: output[2]!, height: output[3]! };
}

type Listener = (displays: readonly Display[]) => void;

// Share a single native observer. A wake carries no borrowed payload or
// geometry. Read a new snapshot only on the JS loop while still subscribed.
export function displayObserver(
	setHandler: (wake: (() => void) | null) => number | undefined,
	snapshot: () => Display[],
) {
	const listeners = new Set<Listener>();
	let pending: (() => void) | undefined;
	let closed = false;
	const wake = () => {
		if (pending || !listeners.size) return;
		// The FFI callback is reused across attachments. A stale JS task
		// must leave any newer attachment's pending task untouched.
		const dispatch = () => {
			if (pending !== dispatch) return;
			pending = undefined;
			const recipients = [...listeners];
			const displays = snapshot();
			for (const listener of recipients) {
				if (listeners.has(listener)) listener(displays);
			}
		};
		pending = dispatch;
		queueMicrotask(dispatch);
	};
	return {
		subscribe(listener: Listener) {
			if (closed) throw new DesktopError("closed");
			if (!listeners.size) check(setHandler(wake));
			// Distinct subscriptions may use the same function.
			const entry: Listener = displays => listener(displays);
			listeners.add(entry);
			return () => {
				if (!listeners.has(entry)) return;
				if (listeners.size === 1) {
					check(setHandler(null));
					pending = undefined;
				}
				listeners.delete(entry);
			};
		},
		stop() {
			closed = true;
			if (listeners.size) setHandler(null);
			pending = undefined;
			listeners.clear();
		},
	};
}
