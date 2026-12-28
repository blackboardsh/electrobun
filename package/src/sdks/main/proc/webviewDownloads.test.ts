import { expect, test } from "bun:test";
import type { Pointer } from "bun:ffi";
import { resolve } from "node:path";
import { createDownloads, type WebviewDownloadEvent, type WebviewDownloadHandler } from "./webviewDownloads";
import type { SaveAsOptions, SaveAsResult } from "./saveAs";

const path = resolve("選択", "Δ.txt");
const requested: WebviewDownloadEvent = {
	webviewId: 7, downloadId: 3, phase: "requested",
	canPause: false, canResume: false, receivedBytes: 0, totalBytes: -1,
	url: "https://example.invalid", filename: "../../unsafe.txt", destinationPath: "", errorMessage: "",
};

function fixture() {
	const events: WebviewDownloadEvent[] = [];
	const queues = new Map<number, string[]>();
	function queueFor(view: number) {
		let queue = queues.get(view);
		if (!queue) {
			queue = [];
			queues.set(view, queue);
		}
		return queue;
	}
	const controls: unknown[][] = [];
	const prompts: SaveAsOptions[] = [];
	const state = { install: 0, control: 0, reads: 0 };
	let wake!: (view: number) => void;
	let finish!: (result: SaveAsResult) => void;
	const api = createDownloads(() => ({
		electrobunConfigureWebviewDownloads(view) {
			wake(view);
			return state.install;
		},
		electrobunReadWebviewDownload(view, bytes, capacity, used) {
			state.reads++;
			const queue = queueFor(view);
			if (!queue.length) return 8;
			const data = new TextEncoder().encode(queue[0]);
			used[0] = data.length;
			if (data.length > capacity) return 7;
			bytes.set(data);
			queue.shift();
			return 0;
		},
		electrobunControlWebviewDownload(view, id, action, destination) {
			controls.push([view, id, action, destination ? new TextDecoder().decode(destination) : null]);
			return state.control;
		},
	}), cb => { wake = cb; return { ptr: 1 as Pointer }; }, options => {
		prompts.push(options);
		return new Promise(resolve => { finish = resolve; });
	});
	return {
		...api, controls, events, queue: queueFor(7), prompts, state,
		configure(handler: WebviewDownloadHandler = event => events.push(event), view = 7) {
			api.configure(view, 10, handler);
		},
		emit(overrides: Partial<WebviewDownloadEvent> = {}) {
			const event = { ...requested, ...overrides };
			queueFor(event.webviewId).push(JSON.stringify(event));
			wake(event.webviewId);
		},
		finish(result: SaveAsResult) { finish(result); },
	};
}

test("a continuously refilled download FIFO yields to another view and the JS turn without a second wake", async () => {
	const f = fixture();
	// Two transfers alternate so the FIFO never empties or needs more than
	// one progress sample per transfer. Configuration supplies the only wake.
	const append = (id: number, phase: WebviewDownloadEvent["phase"], receivedBytes = 0) => {
		const destinationPath = phase === "requested" ? "" : path + id;
		f.queue.push(JSON.stringify({ ...requested, downloadId: id, phase, receivedBytes, destinationPath }));
	};
	append(3, "requested");
	append(4, "requested");
	f.configure(event => {
		f.events.push(event);
		const { downloadId: id, phase, receivedBytes } = event;
		if (phase === "requested") {
			f.control(7, id, "accept", path + id);
			append(id, "started");
		} else if (phase === "started" || phase === "progress") {
			if (receivedBytes === 20) append(id, "completed", receivedBytes);
			else append(id, "progress", receivedBytes + 1);
		}
	});
	let otherViewAt = 0;
	f.configure(() => { otherViewAt = f.events.length; }, 8);
	f.emit({ webviewId: 8 });
	let nextTurnAt = 0;
	setImmediate(() => { nextTurnAt = f.events.length; });
	await Promise.resolve();
	await new Promise<void>(resolve => setImmediate(resolve));
	expect({ otherViewAt, nextTurnAt }).toEqual({ otherViewAt: 32, nextTurnAt: 32 });
	for (const id of [3, 4]) {
		expect(f.events.filter(e => e.downloadId === id).map(e => [e.phase, e.receivedBytes])).toEqual([
			["requested", 0], ["started", 0],
			...Array.from({ length: 20 }, (_, i) => ["progress" as const, i + 1]),
			["completed", 20],
		]);
		expect(f.control(7, id, "cancel")).toBe("invalid_handle");
	}
	f.emit({ downloadId: 5 });
	await Promise.resolve();
	expect(f.events.at(-1)?.downloadId).toBe(5);
});

test("a wake at the yield boundary stays with the original live download session", async () => {
	for (const action of ["continue", "remove", "stop", "replace"] as const) {
		const f = fixture();
		f.configure(event => {
			f.events.push(event);
			// The final read empties Core's queue. A new request can wake us
			// synchronously while the last handler of this turn is running.
			if (f.events.length === 32) f.emit({ downloadId: 17 });
		});
		for (let id = 1; id <= 16; id++) {
			f.emit({ downloadId: id });
			f.emit({ downloadId: id, phase: "cancelled" });
		}
		await Promise.resolve();
		await Promise.resolve();
		expect(f.events).toHaveLength(32);
		if (action === "continue") {
			await new Promise<void>(resolve => setImmediate(resolve));
			expect(f.events).toHaveLength(33);
			expect(f.events.at(-1)?.downloadId).toBe(17);
			expect(f.state.reads).toBe(34); // 33 records and a single empty read.
			continue;
		}
		if (action === "stop") f.stop();
		else f.remove(7);
		if (action === "replace") {
			f.queue.length = 0; // The old native queue was discarded on removal.
			f.configure();
			f.emit({ downloadId: 1 });
			await Promise.resolve();
			expect(f.events).toHaveLength(33);
		}
		const reads = f.state.reads;
		await new Promise<void>(resolve => setImmediate(resolve));
		expect(f.state.reads).toBe(reads);
	}
});

test("consume only native events for this view, including resized records and coalesced wakes", async () => {
	const f = fixture();
	f.queue.push("invalid", JSON.stringify({ ...requested, webviewId: 12 }));
	f.configure();
	expect(f.control(7, 3, "accept", path)).toBe("invalid_handle");
	f.emit({ url: "https://example.invalid/" + "x".repeat(5000) });
	f.emit({ phase: "requested" });
	await Promise.resolve();
	expect(f.events).toHaveLength(1);
	expect(Object.isFrozen(f.events[0])).toBe(true);
	expect(f.control(7, 3, "pause")).toBe("unavailable");
	expect(f.control(8, 3, "cancel")).toBe("invalid_handle");
	expect(f.control(7, 2 ** 32 + 3, "cancel")).toBe("invalid_argument");
	for (const bad of ["relative", path + "\0", path + "\uD800"]) {
		expect(f.control(7, 3, "accept", bad)).toBe("invalid_argument");
	}
	expect(f.controls).toEqual([]);
	expect(f.control(7, 3, "accept", path)).toBe("ok");
	expect(f.control(7, 3, "accept", path)).toBe("denied");
	f.emit({ phase: "started", destinationPath: path });
	f.emit({ phase: "progress", receivedBytes: 1024, canPause: true });
	await Promise.resolve();
	expect(f.control(7, 3, "pause")).toBe("ok");
	expect(f.control(7, 3, "resume")).toBe("unavailable");
	f.emit({ phase: "paused", canResume: true });
	await Promise.resolve();
	expect(f.control(7, 3, "resume")).toBe("ok");
	f.emit({ phase: "completed", destinationPath: path });
	f.emit({ phase: "failed" });
	f.emit();
	await Promise.resolve();
	expect(f.events.map(e => e.phase)).toEqual(["requested", "started", "progress", "paused", "completed"]);
	expect(f.events.at(-1)?.destinationPath).toBe(path);
	expect(f.control(7, 3, "cancel")).toBe("invalid_handle");
	expect(f.controls).toEqual([[7, 3, 1, path + "\0"], [7, 3, 3, null], [7, 3, 4, null]]);
});

test("download destinations are limited to 16 KiB of UTF-8 before native control", async () => {
	const f = fixture();
	f.configure();
	f.emit();
	await Promise.resolve();
	const limit = 16 * 1024;
	const exact = path + "x".repeat(limit - new TextEncoder().encode(path).length);
	// The multibyte prefix keeps both JS strings shorter than the byte limit.
	expect(exact.length + 1).toBeLessThan(limit);
	expect(f.control(7, 3, "accept", exact + "x")).toBe("invalid_argument");
	expect(f.controls).toEqual([]);
	expect(f.control(7, 3, "accept", exact)).toBe("ok");
	expect(f.controls).toEqual([[7, 3, 1, exact + "\0"]]);
});

test("Save As uses the owner window and only accepts an explicitly chosen path", async () => {
	const f = fixture();
	f.configure();
	f.emit();
	await Promise.resolve();
	const result = f.save(7, 3);
	expect(f.prompts[0]?.windowId).toBe(10);
	expect(f.prompts[0]?.filename).toBeUndefined();
	expect(await f.save(7, 3)).toBe("would_block");
	expect(f.control(7, 3, "accept", path)).toBe("would_block");
	expect(f.controls).toEqual([]);
	f.finish({ status: "ok", path });
	expect(await result).toBe("ok");
	expect(f.controls).toEqual([[7, 3, 1, path + "\0"]]);
});

test("dismissal, missing dialog support and denied destinations cancel instead of using a fallback", async () => {
	for (const status of ["cancelled", "unavailable", "denied"] as const) {
		const f = fixture();
		f.configure();
		f.emit();
		await Promise.resolve();
		const result = f.save(7, 3);
		f.state.control = status === "denied" ? 2 : 0;
		f.finish(status === "denied" ? { status: "ok", path } : { status });
		expect(await result).toBe(status);
		expect(f.controls.at(-1)).toEqual([7, 3, 2, null]);
	}
});

test("terminal events, abort and teardown invalidate late dialog replies", async () => {
	for (const reason of ["expired", "abort", "removed", "stop"] as const) {
		const f = fixture();
		f.configure();
		f.emit();
		await Promise.resolve();
		const controller = new AbortController();
		const result = f.save(7, 3, { signal: controller.signal });
		if (reason === "expired") f.emit({ phase: "cancelled" });
		if (reason === "removed") f.remove(7);
		if (reason === "stop") f.stop();
		if (reason === "abort") controller.abort();
		await Promise.resolve();
		expect(f.prompts[0]?.signal?.aborted).toBe(true);
		f.finish({ status: "ok", path });
		expect(await result).toBe("cancelled");
		expect(f.controls).toEqual(reason === "abort" ? [[7, 3, 2, null]] : []);
	}
});

test("installation failure and handler errors never approve a request", async () => {
	const f = fixture();
	f.state.install = 1;
	expect(() => f.configure()).toThrow("unavailable");
	f.emit();
	await Promise.resolve();
	expect(f.events).toEqual([]);
	const g = fixture();
	g.configure(async () => { throw Error("stub"); });
	g.emit();
	await Bun.sleep(0);
	expect(g.controls).toEqual([[7, 3, 2, null]]);
});
