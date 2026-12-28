import { ptr, toArrayBuffer, type Pointer } from "bun:ffi";

type ClipboardImage = {
	clipboardReadImage: (size: Pointer) => Pointer | bigint | null;
	clipboardFreeImage: (data: Pointer | bigint) => void;
};

export function readClipboardImage(symbols: ClipboardImage | undefined): Uint8Array | null {
	// Never request an allocation without its matching release function.
	if (!symbols) return null;
	const sizeBuffer = new BigUint64Array(1);
	const data = symbols.clipboardReadImage(ptr(sizeBuffer));
	if (!data) return null;
	try {
		const size = Number(sizeBuffer[0]);
		if (size === 0) return null;
		if (!Number.isSafeInteger(size)) throw new RangeError("Invalid clipboard image size");
		// The native buffer belongs to the wrapper. Never retain a view into it.
		return new Uint8Array(toArrayBuffer(data, 0, size)).slice();
	} finally {
		symbols.clipboardFreeImage(data);
	}
}

type ListIds = (ids: Pointer, capacity: number, count: Pointer) => number;
const BUFFER_TOO_SMALL = 7;

export function listWindowIds(list: ListIds | undefined): number[] | null {
	if (!list) return null;
	// Avoid a second FFI call in the common case. A window can open or close
	// between snapshots, so consume the count returned with the successful one.
	const count = new Uint32Array(1);
	let ids = new Uint32Array(8);
	for (let attempt = 0; attempt < 4; attempt++) {
		const status = list(ptr(ids), ids.length, ptr(count));
		const length = count[0]!;
		if (status === 0 && length <= ids.length) {
			return Array.from(ids.subarray(0, length));
		}
		if (status !== BUFFER_TOO_SMALL || length <= ids.length) {
			throw new Error(`Failed to list windows (Core status ${status})`);
		}
		ids = new Uint32Array(length);
	}
	throw new Error("Window list kept growing during enumeration");
}
