import { expect, test } from "bun:test";
import type { Display } from "./native";
import { bestDisplay, convertRect, createWindowControls, DesktopError, displayObserver, displaySnapshot } from "./windowDisplay";

const rect = { x: -1900, y: -480, width: 20, height: 30 };
const display: Display = {
	id: 1, isPrimary: false, scaleFactor: 1.5,
	bounds: { x: -1920, y: -500, width: 1920, height: 1080 }, workArea: rect,
};

test("content limits default to zero and Core failures stay distinguishable", () => {
	const seen: unknown[][] = [];
	const ops = createWindowControls(() => ({
		electrobunSetWindowContentLimits(...args) { seen.push(args); return 0; },
		electrobunSetWindowResizable(...args) { seen.push(args); return 6; },
		electrobunSetWindowParent(...args) { seen.push(args); return args[2] ? 8 : 0; },
	}));
	ops.setContentLimits(2, { minHeight: 100, maxWidth: 802.5 });
	ops.setParent(2, null, false);
	expect(() => ops.setParent(2, { id: 1 }, true)).toThrow("would_block");
	expect(() => ops.setParent(2, { id: 2 ** 32 }, false)).toThrow("invalid_handle");
	expect(() => ops.setResizable(2, true)).toThrow(DesktopError);
	expect(() => createWindowControls(() => undefined).setResizable(2, false)).toThrow("unavailable");
	expect(seen).toEqual([[2, 0, 100, 802.5, 0], [2, 0, false], [2, 1, true], [2, true]]);
});

test("display copy retries a larger snapshot and only reads the final length", () => {
	let calls = 0;
	const legacy = () => { throw new Error("legacy getter must not run"); };
	const result = displaySnapshot((primary, bytes, capacity, written) => {
		expect(primary).toBe(1);
		calls++;
		if (capacity < 6000) {
			written[0] = 6000;
			return 7;
		}
		const text = new TextEncoder().encode(JSON.stringify(display));
		bytes.fill(255);
		bytes.set(text);
		written[0] = text.length;
		return 0;
	}, true, legacy);
	expect(calls).toBe(2);
	expect(result).toEqual(display);
});

test("legacy getters are used only on unavailable copy support", () => {
	let calls = 0;
	const legacy = () => { calls++; return "[1]"; };
	expect(displaySnapshot(undefined, false, legacy)).toEqual([1]);
	expect(displaySnapshot(() => 1, false, legacy)).toEqual([1]);
	expect(displaySnapshot(() => 4, false, legacy)).toBeNull();
	for (const n of [0, 4096, 1_048_577]) {
		expect(displaySnapshot((_primary, _bytes, _capacity, size) => {
			size[0] = n;
			return 7;
		}, false, legacy)).toBeNull();
	}
	let retries = 0;
	expect(displaySnapshot((_primary, _bytes, capacity, size) => {
		retries++;
		size[0] = capacity + 1;
		return 7;
	}, false, legacy)).toBeNull();
	expect(retries).toBe(4);
	expect(calls).toBe(2);
});

test("geometry passes logical bounds rather than work area and preserves fractional results", () => {
	const first = { ...display, id: 2, isPrimary: true };
	const match = bestDisplay((data, count, input, index) => {
		expect(count).toBe(2);
		expect([...data]).toEqual([-1920, -500, 1920, 1080, 1.5, 1, -1920, -500, 1920, 1080, 1.5, 0]);
		expect([...input]).toEqual([-1900, -480, 20, 30]);
		index[0] = 1;
		return 0;
	}, rect, [first, display]);
	expect(match).toBe(display);
	expect(bestDisplay(undefined, rect, [])).toBeNull();
	expect(() => bestDisplay(() => 5, rect, [display])).toThrow("invalid_argument");
	expect(convertRect((_data, _input, output) => {
		output.set([30, 30, 30.5, 45]);
		return 0;
	}, display, rect)).toEqual({ x: 30, y: 30, width: 30.5, height: 45 });
	expect(rect.x).toBe(-1900);
});

test("display changes coalesce, detach on last unsubscribe, and stop before shutdown", async () => {
	let wake!: () => void;
	let reads = 0;
	const attached: boolean[] = [];
	const events = displayObserver(callback => {
		if (callback) wake = callback;
		attached.push(!!callback);
		return 0;
	}, () => { reads++; return [display]; });
	const seen: number[] = [];
	const fn = (displays: readonly Display[]) => seen.push(displays[0]!.id);
	const first = events.subscribe(fn);
	const second = events.subscribe(fn);
	expect(reads).toBe(0);
	wake();
	wake();
	first();
	first();
	await Promise.resolve();
	expect(reads).toBe(1);
	expect(seen).toEqual([1]);
	wake();
	second();
	await Promise.resolve();
	expect(reads).toBe(1);
	events.subscribe(fn);
	wake();
	events.stop();
	wake();
	await Promise.resolve();
	expect(attached).toEqual([true, false, true, false]);
	expect(reads).toBe(1);
	expect(() => events.subscribe(fn)).toThrow("closed");
	expect(() => displayObserver(() => 1, () => []).subscribe(fn)).toThrow("unavailable");
});

test("a queued display change expires when the last listener detaches", async () => {
	let wake!: () => void;
	let reads = 0;
	const events = displayObserver(callback => {
		if (callback) wake = callback;
		return 0;
	}, () => { reads++; return [display]; });
	const seen: string[] = [];
	const first = events.subscribe(() => seen.push("first"));
	const nativeWake = wake;
	wake();
	first();
	const second = events.subscribe(() => seen.push("second"));
	expect(wake).toBe(nativeWake);
	await Promise.resolve();
	expect(reads).toBe(0);
	expect(seen).toEqual([]);

	// Queue fresh work before the stale task runs. An intervening wake
	// should still coalesce with the fresh task.
	wake();
	second();
	events.subscribe(() => seen.push("third"));
	queueMicrotask(() => { seen.push("between"); wake(); });
	nativeWake();
	await Promise.resolve();
	await Promise.resolve();
	expect(seen).toEqual(["between", "third"]);
	expect(reads).toBe(1);
});

test("a failed display detach preserves the listener and its pending wake", async () => {
	let wake!: () => void;
	let detachStatus = 8;
	const events = displayObserver(callback => {
		if (!callback) return detachStatus;
		wake = callback;
		return 0;
	}, () => [display]);
	let calls = 0;
	const remove = events.subscribe(() => { calls++; });
	wake();
	expect(remove).toThrow("would_block");
	await Promise.resolve();
	expect(calls).toBe(1);
	detachStatus = 0;
	remove();
	wake();
	await Promise.resolve();
	expect(calls).toBe(1);
});

test("resubscribing during a display snapshot only receives the next change", async () => {
	let wake!: () => void;
	let remove!: () => void;
	let reads = 0;
	const seen: number[] = [];
	const events = displayObserver(callback => {
		if (callback) wake = callback;
		return 0;
	}, () => {
		if (++reads === 1) {
			remove();
			events.subscribe(displays => seen.push(displays[0]!.id));
			wake();
		}
		return [{ ...display, id: reads }];
	});
	remove = events.subscribe(() => seen.push(-1));
	wake();
	await Promise.resolve();
	await Promise.resolve();
	expect(seen).toEqual([2]);
});
