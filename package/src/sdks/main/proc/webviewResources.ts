import type { Pointer } from "bun:ffi";
import { statuses } from "./coreStatus";
import { toCString } from "./ffiCString";
import type { WebviewLifecycleHandler } from "./webviewLifecycle";
import { sandboxedTarget } from "./webviewPolicy";
import { DesktopError } from "./windowDisplay";

export type WebviewResourceRequest = Readonly<{
	/** A decoded relative resource name, never a filesystem path. */
	path: string;
	/** Raw range hint. Core chooses the exact slice after receiving the total. */
	range: string;
	signal: AbortSignal;
}>;
export type WebviewResourceResponse = {
	/** 200 (default) or 400–599 except 416. Core generates 206 and 416. */
	status?: number;
	mime: string;
	/** Full representation length, in bytes. */
	total: number;
	/** Return 1..length bytes from offset. Called serially, at most 64 KiB per read. */
	read(offset: number, length: number, signal: AbortSignal): Uint8Array | Promise<Uint8Array>;
};
export type WebviewResources = {
	/** Exact bundled origin, e.g. views://app. Serves only /__electrobun_resource/. */
	origin: string;
	handle(request: WebviewResourceRequest): WebviewResourceResponse | Promise<WebviewResourceResponse>;
};

// URL has already resolved dot segments and stripped query and fragment.
// Match CefWebviewResources::reserved only for this initial navigation.
function reservedResourceRoute(pathname: string) {
	const first = pathname.match(/[^/]+/)?.[0];
	if (!first) return false;
	let part: string;
	try { part = decodeURIComponent(first); } catch { return false; }
	if (process.platform === "win32" || process.platform === "darwin") {
		return /^__electrobun_resource[ .]*$/i.test(part);
	}
	return part === "__electrobun_resource";
}

export function prepareResources(resources: WebviewResources,
	options: Parameters<typeof sandboxedTarget>[1] & { viewsRoot?: string | null; policy?: unknown }) {
	if (!resources || typeof resources !== "object" || options.viewsRoot != null || options.policy !== undefined ||
		Object.keys(resources).some(key => key !== "origin" && key !== "handle")) {
		throw new DesktopError("invalid_argument");
	}
	const { origin, handle } = resources;
	const { url, target } = sandboxedTarget(origin, options);
	if (typeof handle !== "function" || target.protocol !== "views:" || target.pathname.length < 2 ||
		url.startsWith(origin + "/__electrobun_resource/") || reservedResourceRoute(target.pathname)) {
		throw new DesktopError("invalid_argument");
	}
	return { origin, url, handle };
}

interface API {
	electrobunInstallWebviewResources(view: number, origin: Uint8Array, wake: Pointer): number;
	electrobunReadWebviewResourceEvent(view: number, dst: Uint8Array, capacity: number, length: Uint32Array): number;
	electrobunBeginWebviewResourceResponse(view: number, id: bigint, status: number, mime: Uint8Array,
		total: bigint, offset: BigUint64Array, length: BigUint64Array): number;
	electrobunWriteWebviewResource(view: number, id: bigint, bytes: Uint8Array, length: number): number;
	electrobunCancelWebviewResource(view: number, id: bigint): number;
}

type Transfer = { controller: AbortController; resume?: () => void };
type Session = {
	view: number;
	api: API;
	active: Map<bigint, Transfer>;
	handle: WebviewResources["handle"];
	queued: boolean;
	unsubscribe?: () => void;
};
type Event = { kind: string; requestId: number; path: string; range: string };

function cancel(session: Session, id: bigint, notify: boolean) {
	const transfer = session.active.get(id);
	if (!transfer) return;
	session.active.delete(id);
	transfer.controller.abort();
	transfer.resume?.();
	if (notify) session.api.electrobunCancelWebviewResource(session.view, id);
}

async function respond(session: Session, id: bigint, event: Event) {
	const transfer: Transfer = { controller: new AbortController() };
	const { signal } = transfer.controller;
	session.active.set(id, transfer);
	const { api, view } = session;
	try {
		const { path, range } = event;
		if (typeof path !== "string" || !path || path.length > 4096 || /[\x00-\x1f\x7f\\%?#:\uD800-\uDFFF]/u.test(path) ||
			path.split("/").some(part => !part || part === "." || part === "..") ||
			typeof range !== "string" || !/^[\x20-\x7e]{0,64}$/.test(range)) return;
		const response = await session.handle(Object.freeze({ path, range, signal }));
		if (signal.aborted) return;
		const { status = 200, mime, total } = response;
		if (!Number.isInteger(status) || (status !== 200 && (status < 400 || status > 599 || status === 416)) ||
			!Number.isSafeInteger(total) || total < 0 || typeof response.read !== "function" ||
			typeof mime !== "string" || mime.length > 127 ||
			!/^[a-zA-Z0-9!#$&^_.+-]+\/[a-zA-Z0-9!#$&^_.+-]+$/.test(mime)) return;
		const start = new BigUint64Array(1), length = new BigUint64Array(1);
		if (api.electrobunBeginWebviewResourceResponse(view, id, status, toCString(mime), BigInt(total), start, length) !== 0) return;
		if (start[0]! + length[0]! > BigInt(total)) return;
		let offset = Number(start[0]), remaining = Number(length[0]);
		while (remaining > 0 && !signal.aborted) {
			const capacity = Math.min(remaining, 65536);
			const bytes = await response.read(offset, capacity, signal);
			if (!(bytes instanceof Uint8Array) || !bytes.length || bytes.length > capacity) return;
			while (!signal.aborted) {
				const code = api.electrobunWriteWebviewResource(view, id, bytes, bytes.length);
				if (code === 0) break;
				if (statuses[code] !== "would_block") return;
				// Keep this exact chunk until Core signals capacity. Do not read ahead.
				await new Promise<void>(resolve => { transfer.resume = resolve; });
			}
			offset += bytes.length;
			remaining -= bytes.length;
		}
		if (!signal.aborted) session.active.delete(id);
	} catch {
		// Do not expose host exceptions or partial fallback data to the page.
	} finally {
		if (!signal.aborted && session.active.has(id)) cancel(session, id, true);
	}
}

export function createWebviewResources(
	symbols: () => API | undefined,
	observe: (handler: WebviewLifecycleHandler) => (() => void) | null,
	makeWake: (wake: (view: number) => void) => { ptr: Pointer | null },
) {
	const sessions = new Map<number, Session>();
	let callback: ReturnType<typeof makeWake> | undefined;
	let stopped = false;
	let bytes: Uint8Array | undefined;
	const length = new Uint32Array(1);
	const decoder = new TextDecoder("utf-8", { fatal: true });

	function available() {
		const api = !stopped && symbols();
		if (!api) throw new DesktopError("unavailable");
		return api;
	}

	function remove(view: number) {
		const session = sessions.get(view);
		if (!session) return;
		sessions.delete(view);
		session.unsubscribe?.();
		for (const id of session.active.keys()) cancel(session, id, true);
		if (!sessions.size) bytes = undefined;
	}

	function wake(view: number) {
		const session = sessions.get(view);
		if (!session || session.queued) return;
		session.queued = true;
		queueMicrotask(() => {
			session.queued = false;
			while (sessions.get(view) === session) {
				const dst = bytes ??= new Uint8Array(32768);
				length[0] = 0;
				const code = session.api.electrobunReadWebviewResourceEvent(view, dst, dst.length, length);
				if (statuses[code] === "would_block") return;
				if (code !== 0 || !length[0] || length[0] > dst.length) return remove(view);
				let event: Event;
				try { event = JSON.parse(decoder.decode(dst.subarray(0, length[0]))); }
				catch { return remove(view); }
				if (!event || !Number.isSafeInteger(event.requestId) || event.requestId <= 0) continue;
				const id = BigInt(event.requestId);
				const transfer = session.active.get(id);
				if (event.kind === "cancelled") cancel(session, id, false);
				else if (event.kind === "writable" && transfer?.resume) {
					transfer.resume();
					delete transfer.resume;
				} else if (event.kind === "request" && !transfer) void respond(session, id, event);
			}
		});
	}

	function install(view: number, resources: WebviewResources) {
		const api = available();
		if (sessions.has(view)) throw new DesktopError("denied");
		callback ??= makeWake(wake);
		if (!callback.ptr) throw new DesktopError("unavailable");
		const session: Session = { api, view, active: new Map(), handle: resources.handle, queued: false };
		sessions.set(view, session);
		try {
			let committed = false;
			const unsubscribe = observe(event => {
				if (event.webviewId !== view || sessions.get(view) !== session) return;
				if (event.phase === "destroyed" || event.phase === "renderer-gone") return remove(view);
				// Core synthesizes this cancellation only for lifecycle observers
				// when a new start supersedes an unfinished bootstrap navigation.
				if (!committed && event.phase === "cancelled" && event.reason === "superseded" &&
					event.url === "" && event.code === 0) return;
				if (event.phase === "failed" || event.phase === "cancelled" ||
					(committed && event.phase === "started")) return remove(view);
				if (event.phase === "committed" && event.url !== "about:blank") committed = true;
			});
			if (!unsubscribe) throw new DesktopError("unavailable");
			session.unsubscribe = unsubscribe;
			const status = statuses[api.electrobunInstallWebviewResources(view, toCString(resources.origin), callback.ptr)];
			if (status !== "ok") throw new DesktopError(status ?? "failed");
		} catch (error) {
			remove(view);
			throw error;
		}
	}

	return {
		assertAvailable() { available(); },
		install, remove,
		stop() {
			stopped = true;
			for (const view of sessions.keys()) remove(view);
		},
	};
}
