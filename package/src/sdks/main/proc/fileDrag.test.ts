import { test, expect } from "bun:test";
import { ptr, type Pointer } from "bun:ffi";
import { resolve } from "node:path";
import { createFileDrag, type FileDropEvent } from "./fileDrag";

const first = resolve("測試 Ω.txt");
const second = resolve("🐱.txt");
const token = 0xf000000000000007n;

function fixture() {
	const calls: string[] = [];
	let dropWake: (id: number) => void;
	let dragWake: () => void;
	const input = { start: 0, result: 0, action: 2, paths: [] as string[], inline: false };
	const queue: [string, number][] = [];
	const api = createFileDrag(() => ({
		electrobunSetFileDrop(id, mask, wake) {
			calls.push(wake ? "set:" + mask : "detach");
			queue.length = 0;
			if (wake && input.inline) {
				queue.push([first, 1]);
				dropWake(id);
			}
			return 0;
		},
		electrobunReadFileDrop(_id, bytes, capacity, length, x, y, action) {
			calls.push("read");
			if (!queue.length) return 8;
			const next = queue[0]!;
			const data = new TextEncoder().encode(next[0]);
			length[0] = data.length;
			if (capacity < data.length) return 7;
			bytes.set(data);
			x[0] = 12.5;
			y[0] = -4;
			action[0] = next[1];
			queue.shift();
			return 0;
		},
		electrobunDragFilesWithWake(_id, data, count, mask, _wake, out) {
			calls.push("start:" + mask);
			const pointers = new BigUint64Array(data.buffer, 0, count);
			input.paths = Array.from(pointers, pointer => {
				const offset = Number(pointer - BigInt(ptr(data)));
				return new TextDecoder().decode(data.subarray(offset, data.indexOf(0, offset)));
			});
			if (input.start === 0) {
				out[0] = token;
				if (input.inline) dragWake();
			}
			return input.start;
		},
		electrobunReadDragFiles(_id, t, action) {
			calls.push("result");
			action[0] = input.action;
			return t === token ? input.result : 6;
		},
		electrobunReleaseDragFiles() { calls.push("release"); return 0; },
	}), wake => { dropWake = wake; return { ptr: 1 as Pointer }; },
	wake => { dragWake = wake; return { ptr: 2 as Pointer }; });
	return { ...api, calls, input, queue, drop: () => dropWake(7), complete: () => dragWake() };
}

test("inline and coalesced wakes drain FIFO with view coordinates and bounded retry", async () => {
	const f = fixture();
	f.input.inline = true;
	const events: FileDropEvent[] = [];
	expect(f.setFileDrop(7, e => events.push(e), ["copy", "link"])).toBe("ok");
	const long = resolve("測".repeat(500), second.slice(-6));
	f.queue.push([long, 2], [first, 3], [first, 4]);
	f.drop();
	f.drop();
	await Promise.resolve();
	expect(events).toEqual([
		{ path: first, x: 12.5, y: -4, action: "copy" },
		{ path: long, x: 12.5, y: -4, action: "link" },
	]);
	expect(f.calls).toEqual(["set:3", ...Array(6).fill("read")]);
});

test("replacement inside a handler and detachment suppress stale delivery", async () => {
	const f = fixture();
	const paths: string[] = [];
	f.setFileDrop(7, e => {
		paths.push(e.path);
		f.setFileDrop(7, next => paths.push(next.path), ["link"]);
	}, ["copy"]);
	f.queue.push([first, 1], [second, 1]);
	await Promise.resolve();
	f.queue.push([first, 1], [second, 2]);
	f.drop();
	await Promise.resolve();
	f.queue.push([first, 2]);
	f.drop();
	f.setFileDrop(7, null, []);
	await Promise.resolve();
	expect(paths).toEqual([first, second]);
	expect(f.calls.at(-1)).toBe("detach");
});

test("outbound paths stay NUL-terminated and ordered, inline wake releases once", async () => {
	const f = fixture();
	f.input.inline = true;
	const result = f.dragFiles(7, [first, second], ["copy", "link"]);
	f.complete();
	expect(await result).toEqual({ status: "ok", action: "link" });
	expect(f.input.paths).toEqual([first, second]);
	expect(f.calls).toEqual(["start:3", "result", "release"]);
});

test("reject invalid drag inputs before calling Core", async () => {
	const f = fixture();
	for (const paths of [[], ["relative"], [first + "\0"], [first + "\ud800"], Array(65).fill(first),
		[first + "測".repeat(50000)], Array(10).fill(first + "x".repeat(120000))]) {
		expect(await f.dragFiles(7, paths, ["copy"])).toEqual({ status: "invalid_argument" });
	}
	expect(await f.dragFiles(7, [first], [])).toEqual({ status: "invalid_argument" });
	expect(f.setFileDrop(7, () => {}, ["move" as "copy"])).toBe("invalid_argument");
	expect(f.calls).toEqual([]);
});

test("denied gestures have no token, cancellation and mismatched effects release", async () => {
	const f = fixture();
	f.input.start = 2;
	expect(await f.dragFiles(7, [first], ["copy"])).toEqual({ status: "denied" });
	expect(f.calls).toEqual(["start:1"]);
	f.input.start = 0;
	f.input.inline = true;
	expect(await f.dragFiles(7, [first], ["copy"])).toEqual({ status: "failed" });
	f.input.result = 3;
	expect(await f.dragFiles(7, [first], ["copy"])).toEqual({ status: "cancelled" });
	expect(f.calls.filter(c => c === "release")).toHaveLength(2);
});

test("view removal and shutdown abandon pending drags and detach drops despite late wakes", async () => {
	for (const shutdown of [true, false]) {
		const f = fixture();
		f.setFileDrop(7, () => {}, ["copy"]);
		const result = f.dragFiles(7, [first], ["copy"]);
		if (shutdown) f.stop();
		else f.close(7);
		f.complete();
		f.drop();
		expect(await result).toEqual({ status: shutdown ? "closed" : "invalid_handle" });
		expect(f.calls).toEqual(["set:1", "start:1", "detach", "release"]);
	}
});

test("spurious readiness leaves a pending drag registered", async () => {
	const f = fixture();
	f.input.result = 8;
	const pending = f.dragFiles(7, [first], ["link"]);
	f.complete();
	await Promise.resolve();
	expect(f.calls).toEqual(["start:2", "result"]);
	f.input.result = 0;
	f.complete();
	expect(await pending).toEqual({ status: "ok", action: "link" });
	expect(f.calls.at(-1)).toBe("release");
});
