import { test, expect } from "bun:test";
import { createPointerLock, type PointerMotion } from "./pointerLock";

test("a failed capture never polls and cannot release another window", () => {
	const calls: number[] = [];
	const pointer = createPointerLock((_, operation) => { calls.push(operation); return false; });
	expect(pointer.lock(1, () => {})).toBe(false);
	pointer.stop(1);
	expect(calls).toEqual([1]);
});

test("relative movement, native release and ownership survive a new capture", async () => {
	let focused = true, reads = 0;
	const releases: number[] = [];
	const pointer = createPointerLock((id, op, delta) => {
		if (!op) releases.push(id);
		if (op === 2) delta.set(++reads === 1 ? [-3.5, 7] : [0, 0]);
		return focused;
	});
	const events: PointerMotion[] = [];
	try {
		expect(pointer.lock(1, event => events.push(event))).toBe(true);
		expect(pointer.lock(2, () => {})).toBe(false);
		pointer.stop(2);
		await Bun.sleep(40);
		expect(events).toEqual([{ movementX: -3.5, movementY: 7 }]);
		focused = false; // native Escape, blur or destruction
		await Bun.sleep(40);
		expect(releases).toEqual([1]);
		focused = true;
		expect(pointer.lock(2, () => {})).toBe(true);
		pointer.stop(1);
		pointer.stop(2);
		pointer.stop();
		expect(releases).toEqual([1, 2]);
	} finally { pointer.stop(); }
});
