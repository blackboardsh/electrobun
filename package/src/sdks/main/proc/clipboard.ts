import { statuses } from "./coreStatus";
import { toCString } from "./ffiCString";
import { packPaths, validPaths } from "./filePaths";

export type ClipboardStatus = typeof statuses[number];
type Values = { text: string; html: string; png: Uint8Array; files: string[] };
export type ClipboardFormat = keyof Values;
export type ClipboardContent = {
	text?: string;
	/** Requires a plain text alternative, which may be empty. */
	html?: string;
	png?: Uint8Array;
	files?: readonly string[];
};
export type ClipboardReadResult<F extends ClipboardFormat = ClipboardFormat> =
	| { status: "ok"; value: Values[F] }
	| { status: Exclude<ClipboardStatus, "ok"> };

interface ClipboardAPI {
	electrobunWriteClipboard(text: Uint8Array | null, html: Uint8Array | null, png: Uint8Array | null,
		pngLength: number, files: Uint8Array | null, fileCount: number): number;
	electrobunReadClipboard(format: number, dst: Uint8Array, capacity: number, length: Uint32Array): number;
}

const mib = 1024 * 1024;
const formats = { text: 1, html: 2, png: 4, files: 8 };
const limits = { text: 4 * mib, html: 4 * mib, png: 32 * mib, files: 6 * mib };

function hasPngSignature(bytes: Uint8Array) {
	return bytes[0] === 137 && bytes[1] === 80 && bytes[2] === 78 && bytes[3] === 71 &&
		bytes[4] === 13 && bytes[5] === 10 && bytes[6] === 26 && bytes[7] === 10;
}

function encode(value: string | undefined) {
	if (value === undefined) return null;
	if (typeof value !== "string" || value.length > limits.text || /[\0\uD800-\uDFFF]/u.test(value)) return;
	const bytes = toCString(value);
	return bytes.length <= limits.text + 1 ? bytes : undefined;
}

function decode(format: ClipboardFormat, bytes: Uint8Array): ClipboardReadResult {
	if (format === "png") {
		if (!hasPngSignature(bytes)) return { status: "failed" };
		// A smaller snapshot may have replaced the original between calls.
		return { status: "ok", value: bytes.length === bytes.buffer.byteLength ? bytes : bytes.slice() };
	}
	try {
		const value = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes);
		if (format !== "files") {
			return value.includes("\0") ? { status: "failed" } : { status: "ok", value };
		}
		const paths: unknown = JSON.parse(value);
		if (validPaths(paths)) return { status: "ok", value: paths };
	} catch {
		// Corrupt clipboard data should never be included in diagnostics.
	}
	return { status: "failed" };
}

export function createClipboard(symbols: () => ClipboardAPI | undefined) {
	function write(content: ClipboardContent): ClipboardStatus {
		if (!content || typeof content !== "object" || Object.keys(content).some(key => !Object.hasOwn(formats, key))) {
			return "invalid_argument";
		}
		const { text, html, png, files } = content;
		if (text === undefined && (html !== undefined || (png === undefined && files === undefined))) return "invalid_argument";
		if (png !== undefined && (!(png instanceof Uint8Array) || !hasPngSignature(png) || png.length > limits.png)) return "invalid_argument";
		const plain = encode(text), rich = encode(html);
		if (plain === undefined || rich === undefined) return "invalid_argument";
		const paths = files === undefined ? undefined : packPaths(files);
		if (files !== undefined && !paths) return "invalid_argument";
		const api = symbols();
		if (!api) return "unavailable";
		// Core validates PNG structure and image dimensions before publishing
		// the entire set. Never fall back to a series of destructive writes.
		const code = api.electrobunWriteClipboard(plain, rich, png ?? null, png?.length ?? 0,
			paths?.data ?? null, paths?.count ?? 0);
		return statuses[code] ?? "failed";
	}

	function read<F extends ClipboardFormat>(format: F): ClipboardReadResult<F>;
	function read(format: ClipboardFormat): ClipboardReadResult {
		if (typeof format !== "string" || !Object.hasOwn(formats, format)) return { status: "invalid_argument" };
		const api = symbols();
		if (!api) return { status: "unavailable" };
		// Small reads take one call. Allow bounded growth if another process
		// changes the requested representation between attempts.
		const used = new Uint32Array(1);
		let bytes = new Uint8Array(4096);
		for (let attempt = 0; ; attempt++) {
			used[0] = 0;
			const code = api.electrobunReadClipboard(formats[format], bytes, bytes.length, used);
			const n = used[0]!;
			const status = statuses[code] ?? "failed";
			if (status === "buffer_too_small") {
				if (n <= bytes.length || n > limits[format]) return { status: "failed" };
				if (attempt === 2) return { status };
				bytes = new Uint8Array(n);
				continue;
			}
			if (status !== "ok") return { status };
			if (n > bytes.length) return { status: "failed" };
			return decode(format, bytes.subarray(0, n));
		}
	}
	return { read, write };
}
