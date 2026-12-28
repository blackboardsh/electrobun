import { createReadyWake } from "./readyWake";
import { isAbsolute } from "node:path";
import type { Pointer } from "bun:ffi";
import { toCString } from "./ffiCString";
import { createPathReader, failure, maxPath, type FilePathResult } from "./filePathResult";

export type SaveAsOptions = {
	/** ID of the live BrowserWindow or GpuWindow that owns the dialog. */
	windowId: number;
	/** Absolute starting directory. */
	folder?: string;
	/** Suggested name without any directory components. */
	filename?: string;
	/** Extension hints without leading dots, e.g. ["txt", "tar.gz"]. */
	extensions?: readonly string[];
	signal?: AbortSignal;
};

export type SaveAsResult = FilePathResult;

interface SaveApi {
	electrobunSaveAsWithWake(id: number, folder: Uint8Array, filename: Uint8Array, extensions: Uint8Array,
		wake: Pointer, token: BigUint64Array): number;
	electrobunReadSaveAs(id: number, token: bigint, bytes: Uint8Array, capacity: number, length: Uint32Array): number;
	electrobunCancelSaveAs(id: number, token: bigint): number;
	electrobunReleaseSaveAs(id: number, token: bigint): number;
}

function validate({ windowId, folder = "", filename = "", extensions = [] }: SaveAsOptions) {
	if (!Number.isInteger(windowId) || windowId <= 0 || windowId > 0xffffffff ||
		typeof folder !== "string" || folder.length > maxPath || (folder && !isAbsolute(folder)) ||
		/[\0\uD800-\uDFFF]/u.test(folder) ||
		typeof filename !== "string" || filename.length > 255 || filename === "." || filename === ".." ||
		/[\x00-\x1f\x7f/\\:\uD800-\uDFFF]/u.test(filename) ||
		!Array.isArray(extensions) || extensions.length > 32) return;
	const hints: string[] = [];
	for (const ext of extensions) {
		if (typeof ext !== "string" || ext.length > 63 || !/^[a-zA-Z0-9_+-]+(?:\.[a-zA-Z0-9_+-]+)*$/.test(ext)) return;
		hints.push(ext);
	}
	const dir = toCString(folder);
	const name = toCString(filename);
	if (dir.length > maxPath + 1 || name.length > 256) return;
	return { dir, name, hints: toCString(hints.join(",")) };
}

export function createSaveDialogs(
	symbols: () => SaveApi | undefined,
	makeWake: (wake: () => void) => { ptr: Pointer | null },
) {
	type Reason = "completed" | "abort" | "invalid_handle" | "closed";
	const pending = new Map<bigint, { id: number; finish: (reason: Reason) => void }>();
	// Keep a single callback rooted for the process, including late wakes after release.
	let callback: ReturnType<typeof makeWake> | undefined;
	const wake = createReadyWake(() => {
		for (const dialog of pending.values()) dialog.finish("completed");
	});

	async function saveAs(options: SaveAsOptions): Promise<SaveAsResult> {
		const input = options && validate(options);
		if (!input) return { status: "invalid_argument" };
		const { windowId: id, signal } = options;
		if (signal !== undefined && (!signal || typeof signal.addEventListener !== "function" ||
			typeof signal.removeEventListener !== "function")) return { status: "invalid_argument" };
		if (signal?.aborted) return { status: "cancelled" };
		const api = symbols();
		if (!api) return { status: "unavailable" };
		callback ??= makeWake(wake);
		if (!callback.ptr) return { status: "unavailable" };
		const out = new BigUint64Array(1);
		const code = api.electrobunSaveAsWithWake(id, input.dir, input.name, input.hints, callback.ptr, out);
		const token = out[0]!;
		if (code !== 0 || !token) return failure(code);
		return new Promise<SaveAsResult>((resolve) => {
			function abort() { finish("abort"); }
			const finish = (reason: Reason) => {
				if (!pending.has(token)) return;
				let result: SaveAsResult;
				try {
					if (reason !== "completed") api.electrobunCancelSaveAs(id, token);
					if (reason === "closed" || reason === "invalid_handle") result = { status: reason };
					else {
						// Cancellation is synchronous. A selection may already have won.
						const read = createPathReader((bytes, length) =>
							api.electrobunReadSaveAs(id, token, bytes, bytes.length, length));
						result = read();
						if (result.status === "would_block") return;
					}
				} catch {
					result = { status: "failed" };
				}
				pending.delete(token);
				signal?.removeEventListener("abort", abort);
				api.electrobunReleaseSaveAs(id, token);
				resolve(result);
			};
			pending.set(token, { id, finish });
			signal?.addEventListener("abort", abort, { once: true });
			if (signal?.aborted) abort();
		});
	}

	return {
		saveAs,
		close(id: number) {
			for (const dialog of pending.values()) {
				if (dialog.id === id) dialog.finish("invalid_handle");
			}
		},
		stop() {
			for (const dialog of pending.values()) dialog.finish("closed");
		},
	};
}
