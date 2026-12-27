import type { EventEmitter } from "node:events";
import applicationEvents from "../events/ApplicationEvents";

export type SecondInstance = { argv: string[]; cwd: string };
export type LaunchEvent =
	| { kind: "file" | "url"; url: string }
	| ({ kind: "second-instance" } & SecondInstance);

export type InstanceOptions = {
	identifier: string;
	channel: string;
	profile?: string;
	argv?: readonly string[];
	cwd?: string;
};

const statuses = [
	"ok", "unavailable", "denied", "cancelled", "failed", "invalid_argument",
	"invalid_handle", "buffer_too_small", "would_block", "closed",
] as const;

export class InstanceError extends Error {
	constructor(readonly status: Exclude<typeof statuses[number], "ok">) {
		super(`Instance operation failed (${status})`);
		this.name = "InstanceError";
	}
}

type InstanceAPI = {
	electrobunClaimInstance: (bytes: Uint8Array, length: number, primary: Uint32Array) => number;
	electrobunReleaseInstance: () => number;
};

function check(status: number | undefined) {
	if (status === undefined) throw new InstanceError("unavailable");
	const result = statuses[status];
	if (result !== "ok") throw new InstanceError(result ?? "failed");
}

export function claimInstance(api: InstanceAPI | undefined, options: InstanceOptions): boolean {
	if (!api) throw new InstanceError("unavailable");
	const { identifier, channel, profile, argv = process.argv.slice(2), cwd } = options;
	const bytes = new TextEncoder().encode(JSON.stringify({ identifier, channel, profile, argv, cwd }));
	if (bytes.length > 1 << 20) throw new InstanceError("invalid_argument");
	const primary = new Uint32Array(1);
	check(api.electrobunClaimInstance(bytes, bytes.length, primary));
	return primary[0] === 1;
}

export function releaseInstance(api: InstanceAPI | undefined) {
	check(api?.electrobunReleaseInstance());
}

type Read = (bytes: Uint8Array, capacity: number, length: Uint32Array) => number;
type Pending = { payload: LaunchEvent; size: number };
const maxBytes = 2 << 20;
const maxEvents = 128;
const maxEvent = 1 << 20;

export function isLaunchEvent(name: string | symbol) {
	return name === "launch" || name === "open-url" || name === "second-instance";
}

// Keep events in Core until a listener is attached. If only one event category
// is being handled, retain the others separately so they cannot block it.
// Apply the same count and byte bounds as Core and stop reading at capacity.
export function watchLaunchEvents(
	emitter: EventEmitter,
	subscribe: (wake: () => void) => Read | undefined,
) {
	let read: Read | undefined;
	let scheduled = false;
	let stopped = false;
	const pending: Pending[] = [];
	let retained = 0;
	const listening = () => emitter.listenerCount("launch") ||
		emitter.listenerCount("open-url") || emitter.listenerCount("second-instance");

	// Attach before claiming an instance so cold AppKit opens enter the
	// same FIFO before another process can forward its arguments.
	function attach() {
		if (stopped) return undefined;
		return read ??= subscribe(schedule);
	}

	function schedule() {
		if (scheduled || stopped) return;
		scheduled = true;
		queueMicrotask(() => {
			scheduled = false;
			if (stopped || !listening()) return;
			const next = attach();
			if (next) drain(next);
		});
	}

	function interested(payload: LaunchEvent) {
		return emitter.listenerCount("launch") ||
			emitter.listenerCount(payload.kind === "second-instance" ? "second-instance" : "open-url");
	}

	function emit(payload: LaunchEvent) {
		// A handler added during dispatch must not receive the same open twice.
		const specific = payload.kind === "second-instance"
			? emitter.listenerCount("second-instance") && applicationEvents.secondInstance({ argv: [...payload.argv], cwd: payload.cwd })
			: emitter.listenerCount("open-url") && applicationEvents.openUrl({ url: payload.url });
		if (emitter.listenerCount("launch")) emitter.emit("launch", applicationEvents.launch(payload));
		if (specific && !stopped) emitter.emit(specific.name, specific);
	}

	function drain(next: Read) {
		for (let i = 0; i < pending.length && !stopped;) {
			const event = pending[i]!;
			if (!interested(event.payload)) {
				i++;
				continue;
			}
			pending.splice(i, 1);
			retained -= event.size;
			emit(event.payload);
			if (scheduled) return; // Reentrant listener changes can unlock older entries.
		}

		const length = new Uint32Array(1);
		let bytes = new Uint8Array(1024);
		const decoder = new TextDecoder();
		while (!stopped && listening() && pending.length < maxEvents && retained < maxBytes) {
			const capacity = Math.min(bytes.length, maxBytes - retained);
			const status = next(bytes, capacity, length);
			const n = length[0]!;
			if (status === 7 && n > capacity && n <= maxEvent && n <= maxBytes - retained) {
				bytes = new Uint8Array(n);
				continue;
			}
			if (status !== 0 || !n || n > capacity) return;
			// The native call copied JSON into our own storage. No native string
			// pointer crosses a thread or survives the read.
			const payload: LaunchEvent = JSON.parse(decoder.decode(bytes.subarray(0, n)));
			if (interested(payload)) {
				emit(payload);
				if (scheduled) return;
			} else {
				pending.push({ payload, size: n });
				retained += n;
			}
		}
	}

	const added = (name: string | symbol) => {
		if (isLaunchEvent(name)) schedule();
	};
	emitter.on("newListener", added);
	if (listening()) schedule();
	return {
		attach,
		stop() {
			stopped = true;
			emitter.off("newListener", added);
			pending.length = 0;
		},
	};
}
