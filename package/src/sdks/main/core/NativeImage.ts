import { JSCallback, ptr, toArrayBuffer, type Pointer } from "bun:ffi";
import { closeSync, constants, fstatSync, openSync, readSync } from "node:fs";
import { isAbsolute } from "node:path";
import { ffi } from "../proc/native";
import { statuses } from "../proc/coreStatus";
import { DesktopError } from "../proc/windowDisplay";

export type NativeImageFormat = "rgba" | "png" | "jpeg";
export type NativeImageInfo = {
	/** Physical pixels. */
	width: number;
	height: number;
	/** Thousandths. 1000 is 1x, 2000 is 2x. */
	scale: number;
};
export type NativeImageDecodeOptions = {
	/** Maximum thumbnail edge in pixels. Zero keeps full size. Never enlarges. */
	maxEdge?: number;
	/** Scale metadata in thousandths. Defaults to 1000. */
	scale?: number;
};

const maxEncoded = 32 * 1024 * 1024;
const maxPixels = 16 * 1024 * 1024;
const owner = Symbol("NativeImage");
const handles = new WeakMap<NativeImage, number>();

function handle(image: NativeImage): number {
	const id = handles.get(image);
	if (!id) throw new DesktopError("invalid_handle");
	return id;
}

function api() {
	const core = ffi.images.core();
	if (!core) throw new DesktopError("unavailable");
	return core;
}

function check(code: number | undefined) {
	const status = code === undefined ? "unavailable" : statuses[code];
	if (status !== "ok") throw new DesktopError(status ?? "failed");
}

function integer(value: number, min: number, max: number) {
	return Number.isInteger(value) && value >= min && value <= max;
}

function dimensions(w: number, h: number) {
	return integer(w, 1, 8192) && integer(h, 1, 8192) && w * h <= maxPixels;
}

function readFile(path: string): Uint8Array {
	if (typeof path !== "string" || !isAbsolute(path) || path.includes("\0")) throw new DesktopError("invalid_argument");
	try {
		const fd = openSync(path, constants.O_RDONLY | (constants.O_NONBLOCK ?? 0));
		try {
			const stat = fstatSync(fd);
			if (!stat.isFile() || !integer(stat.size, 1, maxEncoded)) throw new DesktopError("invalid_argument");
			const bytes = new Uint8Array(stat.size);
			let offset = 0;
			while (offset < bytes.length) {
				const count = readSync(fd, bytes, offset, bytes.length - offset, null);
				if (!count) throw new DesktopError("failed");
				offset += count;
			}
			return bytes;
		} finally {
			closeSync(fd);
		}
	} catch (error) {
		if (error instanceof DesktopError) throw error;
		throw new DesktopError("failed");
	}
}

// ImageCopyTo borrows its bytes only for a synchronous call on this thread.
// Reuse the trampoline, but keep output and context scoped to each call, even
// if native code reenters the SDK. Never enqueue these borrowed pointers.
type Capture = { context: Uint8Array; output?: Uint8Array | null };
let active: Capture | undefined;
let sink: JSCallback | null | undefined;

function receive(context: Pointer, data: Pointer, length: number): number {
	const capture = active;
	if (!capture) return 4;
	try {
		if (capture.output !== undefined || !data || !integer(length, 1, maxEncoded) ||
			context !== ptr(capture.context)) {
			capture.output = null;
			return 4;
		}
		capture.output = new Uint8Array(toArrayBuffer(data, 0, length)).slice();
		return 0;
	} catch {
		capture.output = null;
		return 4;
	}
}

function copyEncoded(id: number, kind: number, quality: number) {
	const copy = ffi.images.copyTo();
	if (!copy) return;
	if (sink === undefined) {
		try {
			sink = new JSCallback(receive, { args: ["ptr", "ptr", "u32"], returns: "u32", threadsafe: false });
		} catch {
			sink = null;
		}
	}
	if (!sink?.ptr) return;
	const previous = active;
	const capture: Capture = { context: new Uint8Array(1) };
	active = capture;
	try {
		// The codec can fail after emission. Check its final status first.
		check(copy(id, kind, quality, capture.context, sink.ptr));
		if (!capture.output) throw new DesktopError("failed");
		return capture.output;
	} finally {
		active = previous;
	}
}

/** Immutable, synchronous host image. Release each image, including transform
 * results, in a finally block. Large operations belong off the UI thread. */
export class NativeImage {
	private constructor(key: symbol, create: (out: Uint32Array) => number) {
		if (key !== owner) throw new DesktopError("invalid_argument");
		const out = new Uint32Array(1);
		check(create(out));
		if (!out[0]) throw new DesktopError("failed");
		handles.set(this, out[0]);
	}

	/** Tight top-down, straight-alpha RGBA8. Core copies the caller's bytes. */
	static fromRGBA(bytes: Uint8Array, width: number, height: number, scale = 1000): NativeImage {
		if (!(bytes instanceof Uint8Array) || !dimensions(width, height) ||
			bytes.length !== width * height * 4 || !integer(scale, 1, 16000)) throw new DesktopError("invalid_argument");
		return new NativeImage(owner, out => api().electrobunImageCreate(bytes, bytes.length, width, height, scale, out));
	}

	/** Decode PNG or JPEG bytes. */
	static decode(bytes: Uint8Array, options: NativeImageDecodeOptions = {}): NativeImage {
		if (!options || typeof options !== "object" || Array.isArray(options)) throw new DesktopError("invalid_argument");
		const { maxEdge = 0, scale = 1000 } = options;
		if (!(bytes instanceof Uint8Array) || !integer(bytes.length, 1, maxEncoded) ||
			!integer(maxEdge, 0, 8192) || !integer(scale, 1, 16000)) throw new DesktopError("invalid_argument");
		api(); // Do not create a handle without its matching release operation.
		const decode = ffi.images.decoder();
		if (!decode) throw new DesktopError("unavailable");
		return new NativeImage(owner, out => decode(bytes, bytes.length, maxEdge, scale, out));
	}

	/** Synchronously load one local regular file (absolute path, up to 32 MiB). */
	static fromFile(path: string, options?: NativeImageDecodeOptions): NativeImage {
		api();
		if (!ffi.images.decoder()) throw new DesktopError("unavailable");
		return NativeImage.decode(readFile(path), options);
	}

	info(): NativeImageInfo {
		const out = new Uint32Array(3);
		check(api().electrobunImageInfo(handle(this), out));
		const width = out[0]!, height = out[1]!, scale = out[2]!;
		if (!dimensions(width, height) || !integer(scale, 1, 16000)) throw new DesktopError("failed");
		return { width, height, scale };
	}

	resize(width: number, height: number): NativeImage {
		if (!dimensions(width, height)) throw new DesktopError("invalid_argument");
		return new NativeImage(owner, out => api().electrobunImageTransform(handle(this), 1, 0, 0, width, height, out));
	}

	crop(x: number, y: number, width: number, height: number): NativeImage {
		if (!dimensions(width, height) || !integer(x, 0, 8192 - width) ||
			!integer(y, 0, 8192 - height)) throw new DesktopError("invalid_argument");
		return new NativeImage(owner, out => api().electrobunImageTransform(handle(this), 2, x, y, width, height, out));
	}

	/** Resample to a different scale while preserving logical size. */
	withScale(scale: number): NativeImage {
		if (!integer(scale, 1, 16000)) throw new DesktopError("invalid_argument");
		return new NativeImage(owner, out => api().electrobunImageTransform(handle(this), 3, 0, 0, scale, 0, out));
	}

	/** Returns owned bytes. JPEG uses an opaque white matte and defaults to quality 90. */
	copy(format: NativeImageFormat, quality = format === "jpeg" ? 90 : 0): Uint8Array {
		const kind = format === "rgba" ? 1 : format === "png" ? 2 : format === "jpeg" ? 3 : 0;
		if (!kind || (kind === 3 ? !integer(quality, 1, 100) : quality !== 0)) throw new DesktopError("invalid_argument");
		const id = handle(this);
		if (kind !== 1) {
			const bytes = copyEncoded(id, kind, quality);
			if (bytes) return bytes;
		}
		const copy = api().electrobunImageCopy;
		const used = new Uint32Array(1);
		// Compute the exact RGBA allocation without copying twice. Small encoded
		// icons fit one call too, avoiding a second full codec pass for sizing.
		const raw = kind === 1 ? this.info() : null;
		let bytes = new Uint8Array(raw ? raw.width * raw.height * 4 : 4096);
		for (let attempt = 0; ; attempt++) {
			const status = copy(id, kind, quality, bytes, bytes.length, used);
			const n = used[0]!;
			if (status === 7 && !raw && n > bytes.length && n <= maxEncoded && attempt < 2) {
				bytes = new Uint8Array(n);
				continue;
			}
			check(status);
			if (!n || n > bytes.length || (raw && n !== bytes.length)) throw new DesktopError("failed");
			return n === bytes.length ? bytes : bytes.slice(0, n);
		}
	}

	/** Publish a PNG. For multiple formats use Utils.clipboardWrite with copy("png"). */
	writeClipboard(): void {
		check(ffi.images.clipboard()?.(handle(this)));
	}

	release(): void {
		const id = handles.get(this);
		if (!id) return;
		check(api().electrobunImageRelease(id));
		handles.delete(this);
	}

	[Symbol.dispose]() { this.release(); }
}

export function setTrayNativeImage(trayId: number, image: NativeImage) {
	if (!integer(trayId, 1, 0xffffffff)) throw new DesktopError("invalid_handle");
	check(ffi.images.tray()?.(trayId, handle(image)));
}
