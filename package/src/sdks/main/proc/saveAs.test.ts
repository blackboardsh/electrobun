import { expect, test } from "bun:test";
import type { Pointer } from "bun:ffi";
import { resolve } from "node:path";
import { createSaveDialogs } from "./saveAs";

const token = 0xf000000000000007n;
const path = resolve("測試 Ω.txt");
function fixture(start = 0, sync = false) {
	const calls: string[] = [];
	let wake: () => void;
	let result = 8;
	let bytes = new TextEncoder().encode(path);
	const dialogs = createSaveDialogs(() => ({
		electrobunSaveAsWithWake(id, dir, filename, hints, _wake, out) {
			calls.push("start", ...[dir, filename, hints].map(s => new TextDecoder().decode(s)));
			if (start === 0) {
				out[0] = token + BigInt(id);
				if (sync) wake();
			}
			return start;
		},
		electrobunReadSaveAs(id, t, buffer, capacity, length) {
			calls.push("read");
			if (t !== token + BigInt(id)) return 6;
			if (result !== 0) return result;
			length[0] = bytes.length;
			if (capacity < bytes.length) return 7;
			buffer.set(bytes);
			return 0;
		},
		electrobunCancelSaveAs() {
			calls.push("cancel");
			if (result === 8) result = 3;
			return 0;
		},
		electrobunReleaseSaveAs() { calls.push("release"); return 0; },
	}), fn => { wake = fn; return { ptr: 123 as Pointer }; });
	return {
		...dialogs,
		calls,
		complete(status: number, value = path) {
			result = status;
			bytes = new TextEncoder().encode(value);
			wake();
		},
	};
}

test("synchronous wake waits for token registration and reads long UTF-8 paths", async () => {
	const f = fixture(0, true);
	const folder = resolve("私");
	const result = f.saveAs({ windowId: 1, filename: "Ω.txt", folder, extensions: ["a", "tar.gz"] });
	const long = resolve("測".repeat(500), "Ω.txt");
	f.complete(0, long);
	expect(await result).toEqual({ status: "ok", path: long });
	expect(f.calls).toEqual(["start", folder + "\0", "Ω.txt\0", "a,tar.gz\0", "read", "read", "release"]);
});

test("invalid inputs and pre-aborted requests never open native UI", async () => {
	const f = fixture();
	for (const opts of [{ windowId: 0 }, { windowId: 2 ** 32 }, { filename: "../x" },
		{ folder: path + "\0x" }, { filename: "測".repeat(86) }, { filename: "\uD800" },
		{ extensions: [""] }, { extensions: ["txt,md"] }, { extensions: ["a..b"] }]) {
		expect(await f.saveAs({ windowId: 1, ...opts })).toEqual({ status: "invalid_argument" });
	}
	const controller = new AbortController();
	controller.abort();
	expect(await f.saveAs({ windowId: 1, signal: controller.signal })).toEqual({ status: "cancelled" });
	expect(f.calls).toEqual([]);
});

test("unavailable and busy starts have no token to release", async () => {
	const old = createSaveDialogs(() => undefined, () => { throw Error("unexpected callback"); });
	expect(await old.saveAs({ windowId: 1 })).toEqual({ status: "unavailable" });
	const f = fixture(8);
	expect(await f.saveAs({ windowId: 1 })).toEqual({ status: "would_block" });
	expect(f.calls).not.toContain("release");
});

test("abort consumes the winning outcome and ignores late wakes", async () => {
	for (const done of [true, false]) {
		const f = fixture();
		const controller = new AbortController();
		const result = f.saveAs({ windowId: 1, signal: controller.signal });
		if (done) f.complete(0);
		controller.abort();
		f.complete(3);
		expect(await result).toEqual(done ? { status: "ok", path } : { status: "cancelled" });
		expect(f.calls.slice(4)).toEqual(["cancel", "read", "release"]);
	}
});

test("owner close and shutdown settle without native wakes", async () => {
	const f = fixture();
	const controller = new AbortController();
	const first = f.saveAs({ windowId: 1, signal: controller.signal });
	const second = f.saveAs({ windowId: 2 });
	f.close(1);
	controller.abort();
	expect(await first).toEqual({ status: "invalid_handle" });
	expect(f.calls.slice(8)).toEqual(["cancel", "release"]);
	f.stop();
	expect(await second).toEqual({ status: "closed" });
	expect(f.calls.slice(8)).toEqual(["cancel", "release", "cancel", "release"]);
});

test("dismissal, native errors and malformed paths never expose a destination", async () => {
	for (const [code, value, status] of [
		[3, path, "cancelled"], [2, path, "denied"], [55, path, "failed"],
		[0, "relative", "failed"], [0, path + "\0", "failed"], [0, path.repeat(131072 / path.length + 1), "failed"],
	] as const) {
		const f = fixture();
		const result = f.saveAs({ windowId: 1 });
		f.complete(code, value);
		expect(await result).toEqual({ status });
		expect(f.calls.slice(4)).toEqual(["read", "release"]);
	}
});

test("another dialog's wake leaves pending requests registered", async () => {
	const f = fixture();
	const pending = f.saveAs({ windowId: 1 });
	f.complete(8);
	await Promise.resolve();
	expect(f.calls.slice(4)).toEqual(["read"]);
	f.complete(0);
	expect(await pending).toEqual({ status: "ok", path });
	expect(f.calls.slice(4)).toEqual(["read", "read", "release"]);
});
