import type { Pointer } from "bun:ffi";
import { isAbsolute } from "node:path";
import { statuses } from "./coreStatus";
import { toCString } from "./ffiCString";
import type { SaveAsOptions, SaveAsResult } from "./saveAs";
import { DesktopError } from "./windowDisplay";

// Core's download destination limit excludes the C string terminator.
const maxDestinationBytes = 16 * 1024;
const phases = ["requested", "started", "progress", "completed", "cancelled", "failed", "paused"] as const;
export type DownloadStatus = typeof statuses[number];
export type DownloadSaveOptions = Omit<SaveAsOptions, "windowId">;
export type WebviewDownloadEvent = Readonly<{
	webviewId: number;
	downloadId: number;
	phase: typeof phases[number];
	canPause: boolean;
	canResume: boolean;
	receivedBytes: number;
	/** -1 when the server has not supplied a size. */
	totalBytes: number;
	url: string;
	/** Untrusted suggestion only. Never use as a destination path. */
	filename: string;
	destinationPath: string;
	errorMessage: string;
}>;
export type WebviewDownloadHandler = (event: WebviewDownloadEvent) => void;

interface API {
	electrobunConfigureWebviewDownloads(view: number, wake: Pointer): number;
	electrobunReadWebviewDownload(view: number, dst: Uint8Array, capacity: number, used: Uint32Array): number;
	electrobunControlWebviewDownload(view: number, id: number, action: number, destination: Uint8Array | null): number;
}

const actions = { accept: 1, cancel: 2, pause: 3, resume: 4 } as const;
type Action = keyof typeof actions;
type Transfer = {
	requested: boolean;
	canPause: boolean;
	canResume: boolean;
	dialog: AbortController | null;
};
type Session = {
	api: API;
	windowId: number;
	handler: WebviewDownloadHandler;
	active: Map<number, Transfer>;
	lastId: number;
	queued: boolean;
};

function validId(id: number) {
	return Number.isInteger(id) && id > 0 && id <= 0xffffffff;
}

function validEvent(view: number, event: WebviewDownloadEvent) {
	return event && event.webviewId === view && validId(event.downloadId) && phases.includes(event.phase) &&
		typeof event.canPause === "boolean" && typeof event.canResume === "boolean" &&
		Number.isInteger(event.receivedBytes) && event.receivedBytes >= 0 &&
		Number.isInteger(event.totalBytes) && event.totalBytes >= -1 &&
		typeof event.url === "string" && typeof event.filename === "string" &&
		typeof event.destinationPath === "string" && typeof event.errorMessage === "string";
}

export function createDownloads(
	symbols: () => API | undefined,
	makeWake: (wake: (view: number) => void) => { ptr: Pointer | null },
	saveAs: (options: SaveAsOptions) => Promise<SaveAsResult>,
) {
	const sessions = new Map<number, Session>();
	let callback: ReturnType<typeof makeWake> | undefined;
	let stopped = false;
	let bytes: Uint8Array | undefined;
	const used = new Uint32Array(1);
	const decoder = new TextDecoder("utf-8", { fatal: true });

	function available(handler: WebviewDownloadHandler) {
		if (typeof handler !== "function") throw new DesktopError("invalid_argument");
		const api = !stopped && symbols();
		if (!api) throw new DesktopError("unavailable");
		return api;
	}

	function remove(view: number) {
		const session = sessions.get(view);
		if (!session) return;
		sessions.delete(view);
		for (const transfer of session.active.values()) transfer.dialog?.abort();
		session.active.clear();
		if (!sessions.size) bytes = undefined;
	}

	function control(view: number, id: number, action: Action, path?: string): DownloadStatus {
		if (!validId(id)) return "invalid_argument";
		const session = sessions.get(view);
		const transfer = session?.active.get(id);
		if (!session || !transfer) return "invalid_handle";
		let destination: Uint8Array | null = null;
		if (action === "accept") {
			if (!transfer.requested) return "denied";
			if (transfer.dialog) return "would_block";
			if (typeof path !== "string" || path.length > maxDestinationBytes || !isAbsolute(path) ||
				/[\0\uD800-\uDFFF]/u.test(path)) return "invalid_argument";
			destination = toCString(path);
			if (destination.length > maxDestinationBytes + 1) return "invalid_argument";
		}
		if ((action === "pause" && !transfer.canPause) || (action === "resume" && !transfer.canResume)) {
			return "unavailable";
		}
		const code = session.api.electrobunControlWebviewDownload(view, id, actions[action], destination);
		if (code === 0) {
			transfer.requested = transfer.canPause = transfer.canResume = false;
			if (action === "cancel") transfer.dialog?.abort();
		}
		return statuses[code] ?? "failed";
	}

	async function save(view: number, id: number, options: DownloadSaveOptions = {}): Promise<DownloadStatus> {
		if (!validId(id)) return "invalid_argument";
		const session = sessions.get(view);
		const transfer = session?.active.get(id);
		if (!session || !transfer) return "invalid_handle";
		if (!transfer.requested) return "denied";
		if (transfer.dialog) return "would_block";
		const dialog = transfer.dialog = new AbortController();
		const abort = () => dialog.abort();
		let result: SaveAsResult;
		let signal: AbortSignal | undefined;
		try {
			signal = options?.signal;
			if (signal !== undefined && (!signal || typeof signal.addEventListener !== "function" ||
				typeof signal.removeEventListener !== "function")) {
				signal = undefined;
				throw new TypeError("Invalid abort signal");
			}
			signal?.addEventListener("abort", abort, { once: true });
			if (signal?.aborted) abort();
			// Only the host can supply hints. Never use a page-provided path.
			result = await saveAs({ ...options, windowId: session.windowId, signal: dialog.signal });
		} catch {
			result = { status: "failed" };
		} finally {
			signal?.removeEventListener("abort", abort);
			transfer.dialog = null;
		}
		if (sessions.get(view) !== session || session.active.get(id) !== transfer || !transfer.requested) {
			return "cancelled";
		}
		const status = dialog.signal.aborted ? "cancelled" : result.status === "ok"
			? control(view, id, "accept", result.path) : result.status;
		if (status !== "ok") control(view, id, "cancel");
		return status;
	}

	function deliver(view: number, session: Session, event: WebviewDownloadEvent) {
		if (!validEvent(view, event)) return;
		const { downloadId: id, phase } = event;
		let transfer = session.active.get(id);
		if (phase === "requested") {
			if (id <= session.lastId) return;
			session.lastId = id;
			transfer = { requested: true, canPause: false, canResume: false, dialog: null };
			session.active.set(id, transfer);
		} else if (!transfer) return;
		else {
			transfer.requested = false;
			transfer.canPause = event.canPause;
			transfer.canResume = event.canResume;
			if (phase === "completed" || phase === "failed" || phase === "cancelled") session.active.delete(id);
			transfer.dialog?.abort();
		}
		const onError = () => {
			if (transfer.requested && session.active.get(id) === transfer) control(view, id, "cancel");
		};
		try {
			const result: unknown = session.handler(Object.freeze(event));
			if (result !== undefined) void Promise.resolve(result).catch(onError);
		} catch {
			onError();
		}
	}

	// Only the native FIFO can grant control. Legacy page events never reach it.
	function wake(view: number) {
		const session = sessions.get(view);
		if (!session || session.queued) return;
		session.queued = true;
		const drain = () => {
			for (let i = 0; i < 32 && sessions.get(view) === session; i++) {
				const dst = bytes ??= new Uint8Array(4096);
				used[0] = 0;
				const code = session.api.electrobunReadWebviewDownload(view, dst, dst.length, used);
				const size = used[0]!;
				if (statuses[code] === "buffer_too_small" && size > dst.length && size <= 262144) {
					bytes = new Uint8Array(size);
					continue;
				}
				if (code !== 0 || !size || size > dst.length) {
					session.queued = false;
					if (statuses[code] === "invalid_handle" || statuses[code] === "closed") remove(view);
					return;
				}
				let event: WebviewDownloadEvent;
				try { event = JSON.parse(decoder.decode(dst.subarray(0, size))); }
				catch { continue; }
				deliver(view, session, event);
			}
			// Core wakes only on empty-to-nonempty. Keep this session queued
			// across the yield so a reentrant wake cannot bypass the turn limit.
			if (sessions.get(view) === session) setImmediate(drain);
		};
		queueMicrotask(drain);
	}

	function configure(view: number, windowId: number, handler: WebviewDownloadHandler) {
		const api = available(handler);
		if (sessions.has(view)) throw new DesktopError("denied");
		callback ??= makeWake(wake);
		if (!callback.ptr) throw new DesktopError("unavailable");
		sessions.set(view, { api, windowId, handler, active: new Map(), lastId: 0, queued: false });
		try {
			const status = statuses[api.electrobunConfigureWebviewDownloads(view, callback.ptr)];
			if (status !== "ok") throw new DesktopError(status ?? "failed");
		} catch (error) {
			remove(view);
			throw error;
		}
	}

	return {
		assertAvailable(handler: WebviewDownloadHandler) { available(handler); },
		configure, control, save, remove,
		move(view: number, windowId: number) {
			const session = sessions.get(view);
			if (session) session.windowId = windowId;
		},
		stop() {
			stopped = true;
			for (const view of sessions.keys()) remove(view);
		},
	};
}
