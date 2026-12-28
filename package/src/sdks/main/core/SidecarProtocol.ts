import type { Sidecar } from "./Sidecar";

// EB v1. Keep these numbers in sync with the Zig SDK's wire fixtures.
const HEADER = 12, MAX = 1024 * 1024;
export type SidecarFrame =
	| { kind: 0; id: 0; data: Uint8Array }
	| { kind: 1; id: number; method: string; params: unknown }
	| { kind: 2; id: number; result: unknown }
	| { kind: 3; id: number; code: string; message: string }
	| { kind: 4; id: number };

function invalid(): never {
	throw new TypeError("Invalid EB v1 sidecar frame");
}

function header(kind: number, id: number, size: number) {
	if (!Number.isInteger(kind) || kind < 0 || kind > 4 ||
		!Number.isInteger(id) || id < 0 || id > 0xffffffff || (kind === 0) !== (id === 0) ||
		size > MAX || (kind === 4 ? size !== 0 : kind !== 0 && size === 0)) invalid();
}

function methodValid(value: unknown): value is string {
	return typeof value === "string" && value.length > 0 && value.length <= 128 &&
		!value.includes("\0") && new TextEncoder().encode(value).length <= 128;
}

// Cap nesting before parsing. Brackets inside strings do not count.
function checkDepth(json: string) {
	let depth = 0, quoted = false;
	for (let i = 0; i < json.length; i++) {
		const c = json[i];
		if (quoted && c === "\\") i++;
		else if (c === '"') quoted = !quoted;
		else if (!quoted) {
			if (c === "{" || c === "[") {
				if (++depth > 64) invalid();
			} else if (c === "}" || c === "]") depth--;
		}
	}
}

function encodeJSON(value: unknown): Uint8Array {
	const json = JSON.stringify(value, (_key, item: unknown) => {
		if (typeof item === "undefined" || typeof item === "function" || typeof item === "symbol" ||
			(typeof item === "number" && !Number.isFinite(item))) invalid();
		return item;
	});
	if (json.length > MAX) invalid();
	checkDepth(json);
	return new TextEncoder().encode(json);
}

/** Encode one complete frame. Raw data is never interpreted as text. */
export function encodeSidecarFrame(frame: SidecarFrame): Uint8Array {
	let data: Uint8Array;
	switch (frame.kind) {
		case 0:
			if (!(frame.data instanceof Uint8Array)) invalid();
			data = frame.data;
			break;
		case 1:
			if (!methodValid(frame.method)) invalid();
			data = encodeJSON({ method: frame.method, params: frame.params });
			break;
		case 2:
			data = encodeJSON(frame.result);
			break;
		case 3:
			if (typeof frame.code !== "string" || typeof frame.message !== "string") invalid();
			data = encodeJSON({ code: frame.code, message: frame.message });
			break;
		case 4:
			data = new Uint8Array(0);
			break;
		default: return invalid();
	}
	header(frame.kind, frame.id, data.length);
	const bytes = new Uint8Array(HEADER + data.length);
	bytes.set([0x45, 0x42, 1, frame.kind]);
	const view = new DataView(bytes.buffer);
	view.setUint32(4, frame.id, true);
	view.setUint32(8, data.length, true);
	bytes.set(data, HEADER);
	return bytes;
}

function decode(kind: number, id: number, data: Uint8Array): SidecarFrame {
	if (kind === 0) return { kind: 0, id: 0, data };
	if (kind === 4) return { kind, id };
	let value;
	try {
		const json = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(data);
		checkDepth(json);
		value = JSON.parse(json);
	} catch {
		return invalid();
	}
	if (kind === 2) return { kind, id, result: value };
	if (kind === 1 && methodValid(value?.method) && Object.hasOwn(value, "params")) {
		return { kind, id, method: value.method, params: value.params };
	}
	if (kind === 3 && typeof value?.code === "string" && typeof value.message === "string") {
		return { kind, id, code: value.code, message: value.message };
	}
	return invalid();
}

/** Incremental input for a single stream. Discard after any decoding failure. */
export class SidecarFrameDecoder {
	readonly #header = new Uint8Array(HEADER);
	#have = 0;
	#data: Uint8Array | undefined;
	#id = 0;
	#ended = false;

	push(chunk: Uint8Array, emit: (frame: SidecarFrame) => void) {
		if (this.#ended) invalid();
		try {
			let offset = 0;
			while (offset < chunk.length) {
				const target = this.#data ?? this.#header;
				const n = Math.min(target.length - this.#have, chunk.length - offset);
				target.set(chunk.subarray(offset, offset + n), this.#have);
				offset += n;
				this.#have += n;
				if (this.#have < target.length) return;
				this.#have = 0;
				if (!this.#data) {
					if (target[0] !== 0x45 || target[1] !== 0x42 || target[2] !== 1) invalid();
					const view = new DataView(target.buffer);
					this.#id = view.getUint32(4, true);
					const size = view.getUint32(8, true);
					header(target[3]!, this.#id, size);
					this.#data = new Uint8Array(size);
					if (size) continue;
				}
				const frame = decode(this.#header[3]!, this.#id, this.#data);
				this.#data = undefined;
				emit(frame);
			}
		} catch (error) {
			this.#ended = true;
			this.#data = undefined;
			throw error;
		}
	}

	finish() {
		this.#ended = true;
		if (this.#have || this.#data) invalid();
	}
}

export class SidecarRPCError extends Error {
	constructor(readonly code: string, message: string) {
		super(message);
		this.name = "SidecarRPCError";
	}
}

type Pending = {
	deadline: number;
	resolve: (value: unknown) => void;
	reject: (error: unknown) => void;
	detach: () => void;
};

type Packet = { bytes: Uint8Array; offset: number; id: number; deadline: number | null; cancellation?: true };
type Streams = { onStderr?: (bytes: Uint8Array) => void; onBytes?: (bytes: Uint8Array) => void };

/**
 * A client for a cooperating EB v1 helper. Owns its pipes until close(), never
 * the process itself. Only pumps while requests or cancellation writes exist.
 */
export class SidecarRPC<Methods extends { [K in keyof Methods]: { params: unknown; result: unknown } }> {
	readonly #decoder = new SidecarFrameDecoder();
	readonly #buffer = new Uint8Array(16384);
	readonly #pending = new Map<number, Pending>();
	readonly #queue: Packet[] = [];
	#queuedBytes = 0;
	#nextID = 1;
	#closed = false;
	#stderrClosed = false;
	#timer: ReturnType<typeof setTimeout> | undefined;

	constructor(
		private readonly child: Pick<Sidecar, "read" | "write">,
		private readonly streams: Streams = {},
	) {}

	async request<K extends keyof Methods & string>(
		method: K, params: Methods[K]["params"],
		options: { timeoutMs?: number; signal?: AbortSignal } = {},
	): Promise<Methods[K]["result"]> {
		const { signal, timeoutMs = 30000 } = options;
		if (this.#closed) throw new SidecarRPCError("closed", "RPC client closed");
		if (!Number.isInteger(timeoutMs) || timeoutMs < 1 || timeoutMs > 0x7fffffff) {
			throw new RangeError("Invalid sidecar timeout");
		}
		if (signal?.aborted) throw new SidecarRPCError("cancelled", "Request cancelled");
		if (this.#pending.size >= 32 || this.#nextID > 0xffffffff) {
			throw new SidecarRPCError("would_block", "Sidecar request limit reached");
		}
		const id = this.#nextID++;
		const bytes = encodeSidecarFrame({ kind: 1, id, method, params });
		if (this.#queuedBytes + bytes.length > MAX + HEADER) {
			throw new SidecarRPCError("would_block", "Sidecar write queue full");
		}
		const deadline = Date.now() + timeoutMs;
		return new Promise((resolve, reject) => {
			const abort = () => this.#cancel(id, "cancelled");
			signal?.addEventListener("abort", abort, { once: true });
			this.#pending.set(id, {
				deadline, resolve: value => resolve(value as Methods[K]["result"]), reject,
				detach: () => signal?.removeEventListener("abort", abort),
			});
			this.#queue.push({ id, bytes, deadline, offset: 0 });
			this.#queuedBytes += bytes.length;
			this.#schedule(0);
		});
	}

	#take(id: number) {
		const call = this.#pending.get(id);
		this.#pending.delete(id);
		call?.detach();
		return call;
	}

	#cancel(id: number, reason: "cancelled" | "timeout") {
		const call = this.#take(id);
		if (!call) return;
		call.reject(new SidecarRPCError(reason, "Sidecar request " + reason));
		const i = this.#queue.findIndex(p => p.id === id);
		if (i >= 0 && this.#queue[i]!.offset === 0) {
			this.#queuedBytes -= this.#queue.splice(i, 1)[0]!.bytes.length;
			return;
		}
		// Finish any partial frame, then send cancellations in arrival order
		// before starting another request. Bound completion of our own partial write.
		if (i >= 0) this.#queue[i]!.deadline = Date.now() + 1000;
		const bytes = encodeSidecarFrame({ kind: 4, id });
		const next = this.#queue.findIndex(p => !p.cancellation && p.offset === 0);
		this.#queue.splice(next < 0 ? this.#queue.length : next, 0, {
			bytes, id, offset: 0, deadline: null, cancellation: true,
		});
		this.#queuedBytes += bytes.length;
	}

	#receive(frame: SidecarFrame) {
		if (frame.kind === 0) {
			this.streams.onBytes?.(frame.data);
			return;
		}
		if (frame.kind === 1 || frame.id >= this.#nextID) invalid();
		const call = this.#take(frame.id);
		if (!call) return; // Late reply following a timeout or abort.
		if (frame.kind === 2) call.resolve(frame.result);
		else if (frame.kind === 3) call.reject(new SidecarRPCError(frame.code, frame.message));
		else call.reject(new SidecarRPCError("cancelled", "Helper cancelled request"));
	}

	#schedule(delay: number) {
		if (this.#closed || this.#timer !== undefined || !(this.#pending.size || this.#queue.length)) return;
		this.#timer = setTimeout(() => {
			this.#timer = undefined;
			try {
				this.#pump();
			} catch (error) {
				this.#fail(error);
			}
		}, delay);
	}

	#pump() {
		const now = Date.now();
		for (const [id, call] of this.#pending) {
			if (call.deadline <= now) this.#cancel(id, "timeout");
		}
		// Bound work per turn and drain both streams even when stdin is full.
		for (let i = 0; i < 8 && !this.#closed; i++) {
			let progress = false;
			const packet = this.#queue[0];
			if (packet) {
				// Time spent behind another frame cannot stall this cancellation.
				packet.deadline ??= now + 1000;
				if (packet.deadline <= now) throw new SidecarRPCError("timeout", "Sidecar write stalled");
				const n = this.child.write(packet.bytes.subarray(packet.offset));
				if (n !== null) {
					packet.offset += n;
					progress = true;
					if (packet.offset === packet.bytes.length) {
						this.#queuedBytes -= packet.bytes.length;
						this.#queue.shift();
					}
				}
			}
			if (!this.#stderrClosed) {
				const n = this.child.read("stderr", this.#buffer);
				if (n === 0) this.#stderrClosed = true;
				else if (n !== null) {
					this.streams.onStderr?.(this.#buffer.slice(0, n));
					progress = true;
				}
			}
			if (this.#closed) return;
			const n = this.child.read("stdout", this.#buffer);
			if (n === 0) {
				this.#decoder.finish();
				this.close();
				return;
			}
			if (n !== null) {
				this.#decoder.push(this.#buffer.subarray(0, n), frame => this.#receive(frame));
				progress = true;
			}
			if (!progress) return this.#schedule(4);
		}
		this.#schedule(0);
	}

	#fail(error: unknown) {
		this.#closed = true;
		if (this.#timer !== undefined) clearTimeout(this.#timer);
		this.#queue.length = this.#queuedBytes = 0;
		for (const id of this.#pending.keys()) this.#take(id)!.reject(error);
	}

	close() {
		this.#fail(new SidecarRPCError("closed", "Sidecar RPC channel closed"));
	}
}
