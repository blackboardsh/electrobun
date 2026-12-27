import { expect, test } from "bun:test";
import { createSystemAppearance, type SystemAppearanceSnapshot } from "./systemAppearance";

function fixture() {
	const state = { available: 15, flags: 0, accent: 0xffbbcc80, readStatus: 0, attachStatus: 0, detachStatus: 0 };
	let reads = 0;
	const changes: boolean[] = [];
	let fire!: (available: number, flags: number, accent: number) => void;
	const api = createSystemAppearance((available, flags, accent) => {
		reads++;
		available[0] = state.available;
		flags[0] = state.flags;
		accent[0] = state.accent;
		return state.readStatus;
	}, handler => {
		changes.push(!!handler);
		if (handler) fire = handler;
		return handler ? state.attachStatus : state.detachStatus;
	});
	return { state, api, changes, reads: () => reads, emit: (flags = state.flags) => fire(state.available, flags, state.accent) };
}

test("appearance preserves unsigned alpha and distinguishes false and unknown", () => {
	const { api, state } = fixture();
	expect(api.get()).toEqual({ colorScheme: "light", accentRGBA: 0xffbbcc80, highContrast: false, reducedMotion: false });
	state.available = 12;
	state.flags = 13;
	expect(api.get()).toEqual({ colorScheme: null, accentRGBA: null, highContrast: true, reducedMotion: true });
	state.available = 3;
	state.accent = 0;
	expect(api.get()).toEqual({ colorScheme: "dark", accentRGBA: 0, highContrast: null, reducedMotion: null });
	state.readStatus = 4;
	expect(api.get()).toBeNull();
	const unsupported = createSystemAppearance(() => undefined, () => undefined);
	expect(unsupported.get()).toBeNull();
	expect(unsupported.onChange(() => {})).toBeNull();
});

test("one observer delivers owned changes, skips removed listeners and detaches on shutdown", async () => {
	const f = fixture();
	const events: SystemAppearanceSnapshot[] = [];
	const listener = (value: SystemAppearanceSnapshot) => { events.push(value); };
	f.state.attachStatus = 1;
	expect(f.api.onChange(listener)).toBeNull();
	f.state.attachStatus = 0;
	const off = f.api.onChange(listener)!;
	const off2 = f.api.onChange(listener)!;
	expect(f.changes).toEqual([true, true]);
	await Promise.resolve();
	expect(events).toEqual([]);
	f.emit();
	off();
	off();
	f.state.flags = 1;
	f.emit();
	expect(events).toEqual([]);
	await Promise.resolve();
	expect(events.map(e => e.colorScheme)).toEqual(["light", "dark"]);
	expect(events.every(Object.isFrozen)).toBe(true);
	expect(f.reads()).toBe(0);
	f.emit();
	f.api.stop();
	f.api.stop();
	off2();
	f.emit();
	await Promise.resolve();
	expect(events).toHaveLength(2);
	expect(f.changes).toEqual([true, true, false]);
	expect(f.api.get()).toBeNull();
	expect(f.api.onChange(listener)).toBeNull();
});

test("stale callbacks cannot replay older settings across unsubscribe and reattach", async () => {
	const f = fixture();
	const events: SystemAppearanceSnapshot[] = [];
	const listener = (value: SystemAppearanceSnapshot) => { events.push(value); };
	const off = f.api.onChange(listener)!;
	f.emit(); // posted to JS before detach
	off();
	f.state.flags = 1;
	const off2 = f.api.onChange(listener)!;
	f.emit(0); // stale light-mode callback delivered after reattach into dark mode
	await Promise.resolve();
	expect(events).toEqual([]);
	f.state.flags = 9;
	f.emit();
	f.emit();
	await Promise.resolve();
	expect(events.map(e => e.reducedMotion)).toEqual([true]);
	off2();
	expect(f.changes).toEqual([true, false, true, false]);
});

test("failed native detach drops queued callbacks and retries on shutdown", async () => {
	const f = fixture();
	let calls = 0;
	const off = f.api.onChange(() => calls++)!;
	f.state.detachStatus = 4;
	off();
	f.emit();
	await Promise.resolve();
	expect(calls).toBe(0);
	f.state.detachStatus = 0;
	f.api.stop();
	f.api.stop();
	expect(f.changes).toEqual([true, false, false]);
});
