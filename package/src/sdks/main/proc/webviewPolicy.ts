import type { Pointer } from "bun:ffi";
import { statuses } from "./coreStatus";
import { toCString } from "./ffiCString";
import { DesktopError } from "./windowDisplay";
import type { WebviewLifecycleHandler } from "./webviewLifecycle";

export type WebviewGrant = "camera" | "microphone" | "geolocation";
export type WebviewRequestContext = Readonly<{
	webviewId: number;
	requestId: number;
	documentEpoch: number;
	origin: string;
	method: string;
	/** Aborted on document replacement, renderer loss or removal. */
	signal: AbortSignal;
}>;
export type WebviewMethod = (params: unknown, context: WebviewRequestContext) => unknown;
export type WebviewPolicy = {
	/** Exact canonical HTTPS or views:// origin. No trailing slash. */
	origin: string;
	/** Own enumerable keys only. Handlers may return JSON or a promise of JSON. */
	methods?: Readonly<Record<string, WebviewMethod>>;
	/** Allows the browser to request consent. Does not bypass system consent. */
	grants?: readonly WebviewGrant[];
};

type Launch = {
	url?: string | null;
	sandbox?: boolean;
	html?: string | null;
	preload?: string | null;
	rpc?: unknown;
	hostWebviewId?: number;
	allowedProtocols?: { appData?: boolean; views?: boolean };
};

function invalid(): never { throw new DesktopError("invalid_argument"); }

export function sandboxedTarget(origin: string, options: Launch) {
	const { url } = options;
	if (typeof origin !== "string" || typeof url !== "string" ||
		options.html != null || options.preload != null || options.rpc != null ||
		options.hostWebviewId != null || options.allowedProtocols?.appData ||
		(options.sandbox !== undefined && options.sandbox !== true)) invalid();

	// Only the initial navigation is checked here. Page URLs and JS events
	// never authorize requests. Core checks native document provenance.
	if (!/^(https|views):\/\/[a-z0-9.-]+(?::[1-9][0-9]{0,4})?$/.test(origin) ||
		/[\x00-\x20\x7f\\\uD800-\uDFFF]/u.test(url) ||
		!url.startsWith(origin) || !["", "/", "?", "#"].includes(url.charAt(origin.length))) invalid();
	let target: URL;
	try { target = new URL(url); } catch { return invalid(); }
	if (target.username || target.password || target.protocol + "//" + target.host !== origin ||
		(target.protocol === "views:" && (target.port || options.allowedProtocols?.views === false)) ||
		target.hostname.length > 253 || target.hostname.split(".").some(label => !label || label.length > 63 ||
			label.startsWith("-") || label.endsWith("-"))) invalid();

	return { url, target };
}

export function prepareWebviewPolicy(policy: WebviewPolicy, options: Launch) {
	if (!policy || typeof policy !== "object" || Array.isArray(policy) ||
		Object.keys(policy).some(key => !["origin", "methods", "grants"].includes(key))) invalid();
	const { origin, methods = {}, grants = [] } = policy;
	const { url } = sandboxedTarget(origin, options);
	if (!Object.hasOwn(policy, "origin") ||
		(!Object.hasOwn(policy, "methods") && policy.methods !== undefined) ||
		(!Object.hasOwn(policy, "grants") && policy.grants !== undefined) ||
		typeof methods !== "object" || !methods || Array.isArray(methods) ||
		!Array.isArray(grants) || grants.length > 3) invalid();

	const handlers = new Map(Object.entries(methods));
	if (handlers.size > 64 || (!handlers.size && !grants.length)) invalid();
	for (const [name, handler] of handlers) {
		if (!/^[A-Za-z0-9_.-]{1,64}$/.test(name) || typeof handler !== "function") invalid();
	}
	const permissions = [...grants];
	if (new Set(permissions).size !== permissions.length ||
		permissions.some(grant => !["camera", "microphone", "geolocation"].includes(grant))) invalid();
	return {
		origin, handlers, url,
		config: toCString(JSON.stringify({ origin, methods: [...handlers.keys()], grants: permissions })),
	};
}

type Prepared = ReturnType<typeof prepareWebviewPolicy>;
type API = {
	electrobunConfigureWebviewPolicy(id: number, config: Uint8Array, wake: Pointer | null): number;
	electrobunReadWebviewRequest(id: number, dst: Uint8Array, capacity: number, length: Uint32Array): number;
	electrobunReplyWebviewRequest(id: number, requestId: bigint, success: boolean, json: Uint8Array): number;
};
type Session = {
	policy: Prepared;
	api: API;
	epoch: number;
	queued: boolean;
	active: Map<number, AbortController>;
	unsubscribe?: () => void;
};

// Check serialized JSON, since toJSON may return a different object graph.
function validDepth(json: string) {
	let depth = 0;
	let quoted = false;
	for (let i = 0; i < json.length; i++) {
		const ch = json[i];
		if (ch === '"') quoted = !quoted;
		else if (quoted) {
			if (ch === "\\") i++;
		} else if (ch === "{" || ch === "[") {
			if (++depth > 64) return false;
		} else if (ch === "}" || ch === "]") depth--;
	}
	return true;
}

export function createWebviewPolicies(
	symbols: () => API | undefined,
	observe: (handler: WebviewLifecycleHandler) => (() => void) | null,
	makeWake: (wake: (id: number) => void) => { ptr: Pointer | null },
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

	function cancel(session: Session) {
		const controllers = [...session.active.values()];
		session.active.clear();
		for (const controller of controllers) controller.abort();
	}

	function remove(id: number) {
		const session = sessions.get(id);
		if (!session) return;
		sessions.delete(id);
		session.unsubscribe?.();
		cancel(session);
	}

	async function dispatch(id: number, session: Session, request: Omit<WebviewRequestContext, "signal"> & { params: unknown }) {
		if (!request || request.webviewId !== id || request.origin !== session.policy.origin) return;
		const { requestId, documentEpoch, origin, method } = request;
		if (!Number.isSafeInteger(requestId) || requestId < 1 || !Number.isSafeInteger(documentEpoch) ||
			documentEpoch < 1 || documentEpoch < session.epoch || session.active.has(requestId)) return;
		const handler = session.policy.handlers.get(method);
		if (!handler) return;
		if (documentEpoch > session.epoch) {
			session.epoch = documentEpoch;
			cancel(session);
			if (sessions.get(id) !== session) return;
		}
		const controller = new AbortController();
		const { signal } = controller;
		session.active.set(requestId, controller);
		let result: Uint8Array | undefined;
		try {
			const value = await handler(request.params, Object.freeze({
				webviewId: id, requestId, documentEpoch, origin, method, signal,
			}));
			if (signal.aborted) return;
			const json = JSON.stringify(value);
			if (json !== undefined && json.length <= 32768 && validDepth(json)) result = toCString(json);
		} catch {
			// Handler exceptions and serialization errors may contain private data.
		}
		if (signal.aborted || sessions.get(id) !== session || session.epoch !== documentEpoch) return;
		session.active.delete(requestId);
		// Core consumes once and checks the native document again at delivery.
		if (result && result.length <= 32769) {
			session.api.electrobunReplyWebviewRequest(id, BigInt(requestId), true, result);
		} else {
			session.api.electrobunReplyWebviewRequest(id, BigInt(requestId), false, toCString("null"));
		}
	}

	function wake(id: number) {
		const session = sessions.get(id);
		if (!session || session.queued) return;
		session.queued = true;
		queueMicrotask(() => {
			session.queued = false;
			const dst = bytes ??= new Uint8Array(65536);
			while (sessions.get(id) === session) {
				length[0] = 0;
				const code = session.api.electrobunReadWebviewRequest(id, dst, dst.length, length);
				if (code !== 0) {
					if (statuses[code] === "invalid_handle" || statuses[code] === "closed") remove(id);
					return;
				}
				if (!length[0] || length[0] > dst.length) return;
				try {
					void dispatch(id, session, JSON.parse(decoder.decode(dst.subarray(0, length[0]))));
				} catch {
					// Drop malformed native records without forwarding them to handlers.
				}
			}
		});
	}

	function configure(id: number, policy: Prepared) {
		const api = available();
		if (sessions.has(id)) throw new DesktopError("denied");
		const session: Session = { api, policy, epoch: 0, active: new Map(), queued: false };
		sessions.set(id, session);
		try {
			let ptr: Pointer | null = null;
			if (policy.handlers.size) {
				callback ??= makeWake(wake);
				ptr = callback.ptr;
				if (!ptr) throw new DesktopError("unavailable");
				const unsubscribe = observe(event => {
					if (event.webviewId !== id || sessions.get(id) !== session) return;
					if (event.phase === "destroyed" || event.phase === "renderer-gone") return remove(id);
					// V1 observer epochs can reset independently of policy epochs.
					// Core is authoritative even if a lifecycle notification is lost.
					if (event.phase === "started" || event.phase === "failed" ||
						event.phase === "cancelled") cancel(session);
				});
				if (!unsubscribe) throw new DesktopError("unavailable");
				session.unsubscribe = unsubscribe;
			}
			const status = statuses[api.electrobunConfigureWebviewPolicy(id, policy.config, ptr)];
			if (status !== "ok") throw new DesktopError(status ?? "failed");
		} catch (error) {
			remove(id);
			throw error;
		}
	}

	return {
		assertAvailable() { available(); },
		configure, remove,
		stop() {
			stopped = true;
			for (const id of sessions.keys()) remove(id);
		},
	};
}
