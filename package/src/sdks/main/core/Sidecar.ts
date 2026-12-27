import { ptr } from "bun:ffi";
import { armSidecarExit } from "../proc/sidecarExit";
import { sidecarSymbols } from "../proc/sidecarNative";

export type SidecarOptions = {
	args?: readonly string[];
	env?: Readonly<Record<string, string>>;
};

export type SidecarExit = {
	kind: "exited" | "signal" | "stopped" | "unknown";
	code: number;
};

// Keep these positions in sync with src/core/api.zig.
const statuses = [
	"ok", "unavailable", "denied", "cancelled", "failed", "invalid_argument",
	"invalid_handle", "buffer_too_small", "would_block", "closed",
] as const;
export type SidecarStatus = Exclude<typeof statuses[number], "ok">;

export class SidecarError extends Error {
	constructor(readonly status: SidecarStatus) {
		// Never include launch parameters or environment values.
		super(`Sidecar operation failed (${status})`);
		this.name = "SidecarError";
	}
}

function check(status: number) {
	const result = statuses[status];
	if (result !== "ok") throw new SidecarError(result ?? "failed");
}

function launchBytes(name: string, options: SidecarOptions) {
	if (!options || typeof options !== "object" || Array.isArray(options)) {
		throw new SidecarError("invalid_argument");
	}
	const { args, env } = options;
	if (typeof name !== "string" || name.length > 65536 || !/^[A-Za-z0-9][A-Za-z0-9_-]*$/.test(name)) {
		throw new SidecarError("invalid_argument");
	}
	// Reject oversized input before constructing the JSON string. UTF-16
	// length is a lower bound, so still check the final UTF-8 byte length.
	let remaining = 65536 - name.length;
	const valid = (s: unknown) => {
		if (typeof s !== "string" || s.includes("\0")) return false;
		remaining -= s.length;
		return remaining >= 0;
	};
	if (args !== undefined) {
		if (!Array.isArray(args) || args.length > 1024) throw new SidecarError("invalid_argument");
		for (const arg of args) if (!valid(arg)) throw new SidecarError("invalid_argument");
	}
	if (env !== undefined) {
		if (!env || typeof env !== "object" || Array.isArray(env)) throw new SidecarError("invalid_argument");
		const entries = Object.entries(env);
		if (entries.length > 256 || !entries.every(([key, value]) => valid(key) && valid(value))) {
			throw new SidecarError("invalid_argument");
		}
	}
	const bytes = new TextEncoder().encode(JSON.stringify({ name, args, env }));
	if (bytes.length > 65536) throw new SidecarError("invalid_argument");
	return bytes;
}

function validateBuffer(bytes: Uint8Array) {
	if (!(bytes instanceof Uint8Array) || bytes.length === 0 || bytes.length > 0xffffffff) {
		throw new SidecarError("invalid_argument");
	}
}

// The class factory allows Bun to drop the FFI bindings from named imports
// that do not use sidecars. No native work happens until start().
/** An owned instance of a declared helper in the native main-process worker. */
export const Sidecar = /* @__PURE__ */ (() => class Sidecar {
	readonly #api: NonNullable<ReturnType<typeof sidecarSymbols>>;
	readonly #used = new Uint32Array(1);
	readonly #code = new Uint32Array(1);
	#id: bigint;

	/** Launch by manifest name. Synchronous on the application worker. */
	static start(name: string, options: SidecarOptions = {}): Sidecar {
		return new Sidecar(name, options);
	}

	private constructor(name: string, options: SidecarOptions) {
		const api = sidecarSymbols();
		if (!api) throw new SidecarError("unavailable");
		this.#api = api;
		const bytes = launchBytes(name, options);
		const handle = new BigUint64Array(1);
		check(api.electrobunSidecarStart(ptr(bytes), bytes.length, ptr(handle)));
		this.#id = handle[0]!;
		if (!this.#id) throw new SidecarError("failed");
		armSidecarExit(api.forceExit);
	}

	get #handle() {
		if (!this.#id) throw new SidecarError("invalid_handle");
		return this.#id;
	}

	/** Read into a nonempty buffer. Returns null if pending, 0 at EOF. */
	read(output: "stdout" | "stderr", destination: Uint8Array): number | null {
		if (output !== "stdout" && output !== "stderr") throw new SidecarError("invalid_argument");
		validateBuffer(destination);
		const status = this.#api.electrobunSidecarRead(
			this.#handle, output === "stdout" ? 1 : 2, ptr(destination), destination.length, ptr(this.#used),
		);
		if (statuses[status] === "closed") return 0;
		return this.#transferred(status, destination.length);
	}

	/** Accept all or part of the input. Retry the unwritten suffix later. */
	write(bytes: Uint8Array): number | null {
		validateBuffer(bytes);
		const status = this.#api.electrobunSidecarWrite(this.#handle, ptr(bytes), bytes.length, ptr(this.#used));
		return this.#transferred(status, bytes.length);
	}

	#transferred(status: number, capacity: number) {
		if (statuses[status] === "would_block") return null;
		check(status);
		const n = this.#used[0]!;
		if (!n || n > capacity) throw new SidecarError("failed");
		return n;
	}

	closeInput(): void {
		check(this.#api.electrobunSidecarCloseInput(this.#handle));
	}

	/** Positive timeouts block this worker. Drain both outputs concurrently. */
	wait(timeoutMs = 0): SidecarExit | null {
		if (!Number.isInteger(timeoutMs) || timeoutMs < 0 || timeoutMs > 0xffffffff) {
			throw new SidecarError("invalid_argument");
		}
		const status = this.#api.electrobunSidecarWait(this.#handle, timeoutMs, ptr(this.#used), ptr(this.#code));
		if (statuses[status] === "would_block") return null;
		check(status);
		const kind = (["unknown", "exited", "signal", "stopped"] as const)[this.#used[0]!] ?? "unknown";
		return { kind, code: this.#code[0]! };
	}

	/** Request termination and discard pending bytes. Still call release(). */
	cancel(): void {
		check(this.#api.electrobunSidecarCancel(this.#handle));
	}

	/** Reclaim the instance, terminating an active child. May block the worker. */
	release(): void {
		if (!this.#id) return;
		check(this.#api.electrobunSidecarRelease(this.#id));
		this.#id = 0n;
	}
})();
export type Sidecar = ReturnType<typeof Sidecar.start>;
