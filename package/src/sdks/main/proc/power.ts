import { statuses } from "./coreStatus";
import { toCString } from "./ffiCString";
import { createSystemObserver } from "./systemObserver";

/** Unknown system state is null. sleepNotifications describes platform support. */
export type PowerState = Readonly<{
	externalPower: boolean | null;
	batteryPresent: boolean | null;
	charging: boolean | null;
	batteryPercent: number | null;
	locked: boolean | null;
	sleepNotifications: boolean;
}>;
export type PowerEvent = Readonly<{
	type: "state-changed" | "will-sleep" | "did-wake";
	state: PowerState;
}>;
export type SleepInhibitorKind = "system" | "display";
type Status = typeof statuses[number];
export type SleepInhibitorResult =
	| { status: "ok"; release(): Status }
	| { status: Exclude<Status, "ok"> };

type Handler = (event: number, available: number, flags: number, batteryPercent: number) => void;
interface Inhibitors {
	electrobunAcquireSleepInhibitor(kind: number, reason: Uint8Array, out: BigUint64Array): number;
	electrobunReleaseSleepInhibitor(token: bigint): number;
	electrobunReleaseAllSleepInhibitors(): number;
}

function snapshot(available: number, flags: number, batteryPercent: number): PowerState | null {
	if ((available & 8) && batteryPercent > 100) return null;
	return Object.freeze({
		externalPower: available & 1 ? !!(flags & 1) : null,
		batteryPresent: available & 2 ? !!(flags & 2) : null,
		charging: available & 4 ? !!(flags & 4) : null,
		batteryPercent: available & 8 ? batteryPercent : null,
		locked: available & 16 ? !!(flags & 16) : null,
		sleepNotifications: !!(available & 32),
	});
}

const events = ["state-changed", "will-sleep", "did-wake"] as const;

export function createPower(
	read: (available: Uint32Array, flags: Uint32Array, percent: Uint32Array) => number | undefined,
	setHandler: (handler: Handler | null) => number | undefined,
	inhibitors: () => Inhibitors | undefined,
) {
	const observer = createSystemObserver(setHandler, (event, available, flags, percent): PowerEvent | null => {
		const type = events[event];
		const state = snapshot(available, flags, percent);
		return type && state ? Object.freeze({ type, state }) : null;
	});
	let owner: Inhibitors | undefined;

	function getState(): PowerState | null {
		if (observer.closed) return null;
		const available = new Uint32Array(1), flags = new Uint32Array(1), percent = new Uint32Array(1);
		if (read(available, flags, percent) !== 0 || !available[0]) return null;
		return snapshot(available[0], flags[0]!, percent[0]!);
	}

	function acquireSleepInhibitor(kind: SleepInhibitorKind, reason: string): SleepInhibitorResult {
		if (observer.closed) return { status: "closed" };
		if ((kind !== "system" && kind !== "display") || typeof reason !== "string" ||
			!reason.length || reason.length > 255 || /[\0\uD800-\uDFFF]/u.test(reason)) return { status: "invalid_argument" };
		const bytes = toCString(reason);
		if (bytes.length > 256) return { status: "invalid_argument" };
		const api = inhibitors();
		if (!api) return { status: "unavailable" };
		const out = new BigUint64Array(1);
		const status = statuses[api.electrobunAcquireSleepInhibitor(kind === "system" ? 1 : 2, bytes, out)] ?? "failed";
		if (status !== "ok") return { status };
		const token = out[0]!;
		if (!token) return { status: "failed" };
		owner = api;
		let released = false;
		return {
			status,
			release() {
				if (released || observer.closed) return "invalid_handle";
				// Even a failed native release consumes the handle.
				released = true;
				return statuses[api.electrobunReleaseSleepInhibitor(token)] ?? "failed";
			},
		};
	}

	function stop() {
		observer.stop();
		const api = owner;
		owner = undefined;
		api?.electrobunReleaseAllSleepInhibitors();
	}

	return { getState, onEvent: observer.subscribe, acquireSleepInhibitor, stop };
}
