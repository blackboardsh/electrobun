import { statuses } from "./coreStatus";

const states = ["disabled", "enabled", "requires_approval", "not_found"] as const;
export type LoginItemState = typeof states[number];
export type LifecycleStatus = typeof statuses[number];
export type LoginItemResult = {
	status: LifecycleStatus;
	/** A denied request can still report requires_approval. */
	state: LoginItemState | null;
};

export function loginItem(run: (state: Uint32Array) => number | undefined): LoginItemResult {
	// Do not mistake an unwritten output parameter for a disabled login item.
	const out = new Uint32Array([0xffffffff]);
	const code = run(out);
	if (code === undefined) return { status: "unavailable", state: null };
	const status = statuses[code] ?? "failed";
	const state = states[out[0]!] ?? null;
	if (status === "ok" && !state) return { status: "failed", state: null };
	return { status, state };
}

export function relaunchArguments(args: readonly string[]): Uint8Array | null {
	if (!Array.isArray(args) || args.length > 4096) return null;
	// Bound input before serialization, then check escaped UTF-8 length too.
	let remaining = 65536;
	const validated: string[] = [];
	for (const arg of args) {
		if (typeof arg !== "string" || arg.length > remaining || /[\0\uD800-\uDFFF]/u.test(arg)) return null;
		remaining -= arg.length;
		validated.push(arg);
	}
	const bytes = new TextEncoder().encode(JSON.stringify(validated));
	return bytes.length <= 65536 ? bytes : null;
}
