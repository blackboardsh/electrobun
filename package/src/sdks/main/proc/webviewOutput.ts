import type { Pointer } from "bun:ffi";
import { isAbsolute } from "node:path";
import { statuses } from "./coreStatus";
import { toCString } from "./ffiCString";
import { maxPath, type FilePathResult } from "./filePathResult";
import { createReadyWake } from "./readyWake";
import type { SaveAsOptions, SaveAsResult } from "./saveAs";

/** Points at 72 per inch. Swap width and height for landscape. */
export type WebviewPageSettings = {
	width: number;
	height: number;
	marginTop: number;
	marginRight: number;
	marginBottom: number;
	marginLeft: number;
};

export type WebviewOutputCapabilities = {
	print: boolean;
	pdf: boolean;
	png: boolean;
	printPageSettings: boolean;
	pdfPageSettings: boolean;
	/** Print success only means the dialog launch was accepted. */
	printLaunchOnly: boolean;
};

export type WebviewPrintOptions = { page?: WebviewPageSettings; signal?: AbortSignal };
export type WebviewPNGOptions = { signal?: AbortSignal } & (
	| { path: string; saveAs?: never }
	| { saveAs: Pick<SaveAsOptions, "folder" | "filename">; path?: never }
);
export type WebviewPDFOptions = WebviewPNGOptions & { page?: WebviewPageSettings };
export type WebviewExportResult = FilePathResult;
type Status = typeof statuses[number];
export type WebviewPrintResult = { status: Status };

interface OutputAPI {
	electrobunWebviewOutputCapabilities(id: number, flags: Uint32Array): number;
	electrobunStartWebviewOutputWithWake(id: number, kind: number, path: Uint8Array | null,
		page: Uint8Array | null, wake: Pointer, token: BigUint64Array): number;
	electrobunReadWebviewOutput(id: number, token: bigint): number;
	electrobunCancelWebviewOutput(id: number, token: bigint): number;
	electrobunReleaseWebviewOutput(id: number, token: bigint): number;
}
interface DocumentAPI {
	electrobunGetWebviewOutputDocument(id: number, document: BigUint64Array): number;
	electrobunStartWebviewOutputForDocumentWithWake(id: number, document: bigint, kind: number,
		path: Uint8Array | null, page: Uint8Array | null, wake: Pointer, token: BigUint64Array): number;
}
type View = { id: number; windowId: number; isRemoved: boolean };
type Pending = { finish: (reason?: "invalid_handle" | "closed" | "cancelled") => void };

function settings(page: WebviewPageSettings | undefined) {
	if (page === undefined) return null;
	if (!page || typeof page !== "object" || Object.keys(page).length !== 6) return;
	const { width, height, marginTop, marginRight, marginBottom, marginLeft } = page;
	const values = { width, height, marginTop, marginRight, marginBottom, marginLeft };
	if (!Object.values(values).every(Number.isFinite) ||
		width < 36 || height < 36 || width > 14400 || height > 14400 ||
		Math.min(marginTop, marginRight, marginBottom, marginLeft) < 0 ||
		width - marginLeft - marginRight < 1 || height - marginTop - marginBottom < 1) return;
	return toCString(JSON.stringify(values));
}

export function createWebviewOutput(
	symbols: () => OutputAPI | undefined,
	saveAs: (options: SaveAsOptions) => Promise<SaveAsResult>,
	makeWake: (wake: () => void) => { ptr: Pointer | null },
	documentSymbols: () => DocumentAPI | undefined,
) {
	const pending = new Map<number, Pending>();
	let stopped = false;
	let callback: ReturnType<typeof makeWake> | undefined;
	const wake = createReadyWake(() => {
		for (const task of pending.values()) task.finish();
	});

	function capabilities(view: View): WebviewOutputCapabilities | null {
		if (stopped || view.isRemoved) return null;
		const out = new Uint32Array(1);
		if (symbols()?.electrobunWebviewOutputCapabilities(view.id, out) !== 0) return null;
		const flags = out[0]!;
		return {
			print: !!(flags & 1), pdf: !!(flags & 2), png: !!(flags & 4),
			printPageSettings: !!(flags & 8), pdfPageSettings: !!(flags & 16),
			printLaunchOnly: !!(flags & 32),
		};
	}

	function run(view: View, kind: 1, options: WebviewPrintOptions): Promise<WebviewPrintResult>;
	function run(view: View, kind: 2 | 4, options: WebviewPDFOptions): Promise<WebviewExportResult>;
	async function run(view: View, kind: 1 | 2 | 4, options: WebviewPrintOptions | WebviewPDFOptions) {
		const { id } = view;
		if (stopped) return { status: "closed" };
		if (view.isRemoved) return { status: "invalid_handle" };
		if (pending.has(id)) return { status: "would_block" };
		if (!options || typeof options !== "object" || Array.isArray(options)) return { status: "invalid_argument" };
		const { signal, page } = options;
		if (signal !== undefined && (!signal || typeof signal.addEventListener !== "function" ||
			typeof signal.removeEventListener !== "function")) return { status: "invalid_argument" };
		if (signal?.aborted) return { status: "cancelled" };
		const config = settings(page);
		if (config === undefined || (kind === 4 && config)) return { status: "invalid_argument" };
		const { path: requestedPath, saveAs: dialog } = options as WebviewPDFOptions;
		if (kind === 1 ? (requestedPath !== undefined || dialog !== undefined)
			: (requestedPath === undefined) === (dialog === undefined)) return { status: "invalid_argument" };

		const api = symbols();
		if (!api) return { status: "unavailable" };
		callback ??= makeWake(wake);
		if (!callback.ptr) return { status: "unavailable" };
		const pointer = callback.ptr;

		let path = requestedPath;
		let guard: { api: DocumentAPI; document: bigint } | undefined;
		const extension = kind === 2 ? "pdf" : "png";
		if (dialog !== undefined) {
			if (!dialog || typeof dialog !== "object" || Array.isArray(dialog)) return { status: "invalid_argument" };
			// Core checks support at start. Only preflight when we would otherwise
			// prompt the user for a destination we cannot use.
			const out = new Uint32Array(1);
			const code = api.electrobunWebviewOutputCapabilities(id, out);
			if (code !== 0) return { status: statuses[code] ?? "failed" };
			if (!(out[0]! & kind) || (config && !(out[0]! & 16))) return { status: "unavailable" };
			// Navigation can replace a document without changing its URL. Capture
			// an opaque identity before yielding; the renderer checks it atomically
			// at start. A stale ticket must never retry as unguarded output.
			const docs = documentSymbols();
			if (!docs) return { status: "unavailable" };
			const ticket = new BigUint64Array(1);
			const captured = docs.electrobunGetWebviewOutputDocument(id, ticket);
			if (captured !== 0) return { status: statuses[captured] ?? "failed" };
			if (!ticket[0]) return { status: "failed" };
			guard = { api: docs, document: ticket[0] };

			const controller = new AbortController();
			let interrupted: Status | undefined;
			const abort = () => controller.abort();
			pending.set(id, { finish(reason) {
				if (!reason) return; // unrelated output wake during Save As
				interrupted = reason;
				abort();
			} });
			signal?.addEventListener("abort", abort, { once: true });
			try {
				const result = await saveAs({
					...dialog, windowId: view.windowId, extensions: [extension], signal: controller.signal,
				});
				if (interrupted) return { status: interrupted };
				if (signal?.aborted) return { status: "cancelled" };
				if (result.status !== "ok") return result;
				path = result.path;
			} finally {
				signal?.removeEventListener("abort", abort);
				pending.delete(id);
			}
		}
		let destination: Uint8Array | null = null;
		if (kind !== 1) {
			if (typeof path !== "string" || path.length > maxPath || !isAbsolute(path) ||
				!path.toLowerCase().endsWith("." + extension) || /[\0\uD800-\uDFFF]/u.test(path)) return { status: "invalid_argument" };
			destination = toCString(path);
			if (destination.length > maxPath + 1) return { status: "invalid_argument" };
		}

		if (stopped) return { status: "closed" };
		if (view.isRemoved) return { status: "invalid_handle" };
		if (signal?.aborted) return { status: "cancelled" };
		const tokenOut = new BigUint64Array(1);
		const start = guard
			? guard.api.electrobunStartWebviewOutputForDocumentWithWake(
				id, guard.document, kind, destination, config, pointer, tokenOut,
			)
			: api.electrobunStartWebviewOutputWithWake(id, kind, destination, config, pointer, tokenOut);
		if (start !== 0) return { status: statuses[start] ?? "failed" };
		const token = tokenOut[0]!;
		if (!token) return { status: "failed" };
		const status = await new Promise<Status>(resolve => {
			const abort = () => finish("cancelled");
			const finish: Pending["finish"] = reason => {
				if (pending.get(id)?.finish !== finish) return;
				if (reason) api.electrobunCancelWebviewOutput(id, token);
				const result = statuses[api.electrobunReadWebviewOutput(id, token)] ?? "failed";
				if (result === "would_block") return;
				pending.delete(id);
				signal?.removeEventListener("abort", abort);
				api.electrobunReleaseWebviewOutput(id, token);
				resolve(reason && reason !== "cancelled" && result !== "ok" ? reason : result);
			};
			pending.set(id, { finish });
			signal?.addEventListener("abort", abort, { once: true });
			// Completion may have raced registration or happened inline.
			finish(signal?.aborted ? "cancelled" : undefined);
		});
		return status === "ok" && path !== undefined ? { status, path } : { status };
	}

	return {
		capabilities,
		run,
		close(id: number) { pending.get(id)?.finish("invalid_handle"); },
		stop() {
			stopped = true;
			for (const task of pending.values()) task.finish("closed");
		},
	};
}
