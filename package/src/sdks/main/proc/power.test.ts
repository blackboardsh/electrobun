import { expect, test } from "bun:test";
import { createPower, type PowerEvent } from "./power";

// Private ABI doubles only. Never acquire a real sleep assertion or change
// system, session, battery or display settings.
function fixture() {
	const calls: unknown[] = [];
	const sample = { available: 63, flags: 2, percent: 0 };
	const status = { read: 0, attach: 0, acquire: 0, release: 0 };
	let nextToken = 0xf000000000000007n;
	let notify!: (event: number, available: number, flags: number, percent: number) => void;
	const api = createPower((available, flags, percent) => {
		available[0] = sample.available;
		flags[0] = sample.flags;
		percent[0] = sample.percent;
		return status.read;
	}, handler => {
		calls.push(handler ? "attach" : "detach");
		if (handler) notify = handler;
		return handler ? status.attach : 0;
	}, () => ({
		electrobunAcquireSleepInhibitor(kind, reason, token) {
			calls.push([kind, new TextDecoder().decode(reason)]);
			token[0] = nextToken++;
			return status.acquire;
		},
		electrobunReleaseSleepInhibitor(token) {
			calls.push(token);
			return status.release;
		},
		electrobunReleaseAllSleepInhibitors() { calls.push("release all"); return 0; },
	}));
	return { api, sample, status, calls, emit: (event: number) => notify(event, sample.available, sample.flags, sample.percent) };
}

test("empty battery is distinct from unknown power and lock fields", () => {
	const { api, sample, status, calls } = fixture();
	expect(api.getState()).toEqual({
		externalPower: false, batteryPresent: true, charging: false,
		batteryPercent: 0, locked: false, sleepNotifications: true,
	});
	sample.percent = 101;
	expect(api.getState()).toBeNull();
	sample.available = 17;
	sample.flags = 31;
	expect(api.getState()).toEqual({
		externalPower: true, batteryPresent: null, charging: null,
		batteryPercent: null, locked: true, sleepNotifications: false,
	});
	status.read = 1;
	expect(api.getState()).toBeNull();
	expect(calls).toEqual([]);
});

test("one native observer, ordered sleep edges and listener changes during dispatch", async () => {
	const { api, calls, emit, sample, status } = fixture();
	const events: PowerEvent[] = [];
	status.attach = 1;
	expect(api.onEvent(() => {})).toBeNull();
	status.attach = 0;
	const off = api.onEvent(event => { events.push(event); off2(); })!;
	const off2 = api.onEvent(() => { throw new Error("removed observer"); })!;
	expect(calls).toEqual(["attach", "attach"]);
	expect(events).toEqual([]);
	emit(0);
	emit(1);
	sample.flags = 16;
	emit(2);
	emit(7);
	expect(events).toEqual([]);
	await Promise.resolve();
	expect(events.map(e => [e.type, e.state.locked])).toEqual([
		["state-changed", false], ["will-sleep", false], ["did-wake", true],
	]);
	emit(0);
	off();
	off();
	const late = api.onEvent(event => events.push(event))!;
	await Promise.resolve();
	expect(events).toHaveLength(3);
	emit(0);
	api.stop();
	late();
	emit(0);
	await Promise.resolve();
	expect(events).toHaveLength(3);
	expect(calls).toEqual(["attach", "attach", "detach", "attach", "detach"]);
});

test("inhibitors preserve opaque 64-bit tokens, consume failures once and release on shutdown", () => {
	const { api, calls, status } = fixture();
	api.onEvent(() => {});
	const a = api.acquireSleepInhibitor("display", "絵".repeat(85));
	const b = api.acquireSleepInhibitor("system", "sync");
	if (a.status !== "ok" || b.status !== "ok") throw new Error("mock acquisition failed");
	status.release = 4;
	expect(a.release()).toBe("failed");
	expect(a.release()).toBe("invalid_handle");
	api.stop();
	api.stop();
	expect(b.release()).toBe("invalid_handle");
	expect(api.acquireSleepInhibitor("system", "sync")).toEqual({ status: "closed" });
	expect(calls).toEqual([
		"attach", [2, "絵".repeat(85) + "\0"], [1, "sync\0"], 0xf000000000000007n, "detach", "release all",
	]);
});

test("reject invalid reasons and report unsupported Core without acquiring", () => {
	const { api, calls, status } = fixture();
	for (const reason of ["", "nul\0", "\ud800", "絵".repeat(86)]) {
		expect(api.acquireSleepInhibitor("system", reason)).toEqual({ status: "invalid_argument" });
	}
	expect(calls).toEqual([]);
	status.acquire = 2;
	expect(api.acquireSleepInhibitor("display", "test")).toEqual({ status: "denied" });
	api.stop();
	expect(calls).toEqual([[2, "test\0"]]);
	const old = createPower(() => undefined, () => undefined, () => undefined);
	expect(old.getState()).toBeNull();
	expect(old.onEvent(() => {})).toBeNull();
	expect(old.acquireSleepInhibitor("display", "test")).toEqual({ status: "unavailable" });
});
