import { expect, test } from "bun:test";
import { existsSync } from "node:fs";
import type { Pointer } from "bun:ffi";
import type { WebviewLifecycleEvent, WebviewLifecycleHandler } from "./webviewLifecycle";
import { createWebviewResources, prepareResources, type WebviewResources } from "./webviewResources";

const origin = "views://app";
const url = origin + "/index.html";
const token = Number.MAX_SAFE_INTEGER;
const defaults = { mime: "application/octet-stream", total: 12, read: () => new Uint8Array(12) };

function fixture(handle: WebviewResources["handle"] = () => defaults) {
	let wake!: (view: number) => void;
	let observer: WebviewLifecycleHandler | undefined;
	const queue: string[] = [];
	const calls: string[] = [];
	const writes: Uint8Array[] = [];
	const state = { offset: 0, length: 12, install: 0, begin: 0, write: 0 };
	const api = createWebviewResources(() => ({
		electrobunInstallWebviewResources(view, encoded) {
			calls.push(new TextDecoder().decode(encoded));
			wake(view);
			return state.install;
		},
		electrobunReadWebviewResourceEvent(_view, dst, _capacity, used) {
			if (!queue.length) return 8;
			const bytes = new TextEncoder().encode(queue.shift());
			dst.set(bytes);
			used[0] = bytes.length;
			return 0;
		},
		electrobunBeginWebviewResourceResponse(view, id, status, mime, total, offset, length) {
			calls.push(`begin ${view} ${id} ${status} ${new TextDecoder().decode(mime)} ${total}`);
			offset[0] = BigInt(state.offset);
			length[0] = BigInt(state.length);
			return state.begin;
		},
		electrobunWriteWebviewResource(_view, _id, bytes, count) {
			calls.push("write " + count);
			writes.push(bytes);
			return state.write;
		},
		electrobunCancelWebviewResource(_view, id) {
			calls.push("cancel " + id);
			return 0;
		},
	}), cb => {
		observer = cb;
		return () => { observer = undefined; };
	}, cb => { wake = cb; return { ptr: 1 as Pointer }; });
	return {
		...api, state, calls, writes,
		configure() { api.install(7, { origin, handle }); },
		emit(kind = "request", path = "video/測.bin") {
			queue.push(JSON.stringify({ kind, path, range: "bytes=3-", requestId: token }));
			wake(7);
		},
		event(phase: WebviewLifecycleEvent["phase"], target = url, reason = "") {
			observer?.({ webviewId: 7, phase, url: target, reason, code: 0 } as WebviewLifecycleEvent);
		},
	};
}

const vectors = import.meta.dir + "/../../zig";
test.skipIf(!existsSync(vectors))("resource entry routes match CEF reservation rules", async () => {
	const resources = { origin, handle: () => defaults };
	const cases = await Bun.file(vectors + "/resource-routes.txt").text();
	for (const row of cases.trim().split(/\r?\n/)) {
		const [mode, path] = row.split(" ");
		const blocked = mode === "block" || (mode === "fold" && ["darwin", "win32"].includes(process.platform));
		const prepare = () => prepareResources(resources, { url: origin + path });
		if (blocked) expect(prepare).toThrow("invalid_argument");
		else expect(prepare().url).toBe(origin + path);
	}
});

test("resources require one sandboxed bundled document and never accept remote URLs or generic privileges", () => {
	const resources = { origin, handle: () => defaults };
	expect(prepareResources(resources, { url }).origin).toBe(origin);
	for (const bad of [
		{ url: "views://app.evil/page" }, { url: origin + "/__electrobun_resource/asset" },
		{ url: "file:///page" }, { sandbox: false }, { rpc: {} }, { html: "test" }, { policy: {} },
		{ preload: "script" }, { hostWebviewId: 5 }, { viewsRoot: "custom" }, { allowedProtocols: { appData: true } },
	]) expect(() => prepareResources(resources, { url, ...bad })).toThrow("invalid_argument");
	for (const host of ["https://app.invalid", "views://APP", "views://app:10", "views://a.b/"]) {
		expect(() => prepareResources({ ...resources, origin: host }, { url: host + "/page" })).toThrow("invalid_argument");
	}
	const missing = createWebviewResources(() => undefined, () => null, () => ({ ptr: null }));
	expect(() => missing.install(7, resources)).toThrow("unavailable");
	const f = fixture();
	f.state.install = 1;
	expect(() => f.configure()).toThrow("unavailable");
});

test("Core selects the exact slice, a blocked write retries its chunk without reading ahead", async () => {
	const reads: number[][] = [];
	const requests: string[] = [];
	const f = fixture(request => {
		requests.push(request.path, request.range);
		return { ...defaults, total: 80000, read(offset, size) {
			reads.push([offset, size]);
			return new Uint8Array(size);
		} };
	});
	f.state.offset = 3;
	f.state.length = 65539;
	f.state.write = 8;
	f.configure();
	f.emit();
	await Bun.sleep(0);
	expect(requests).toEqual(["video/測.bin", "bytes=3-"]);
	expect(reads).toEqual([[3, 65536]]);
	expect(f.writes).toHaveLength(1);
	f.state.write = 0;
	f.emit("writable");
	await Bun.sleep(0);
	expect(reads).toEqual([[3, 65536], [65539, 3]]);
	expect(f.writes[0]).toBe(f.writes[1]);
	expect(f.calls).toEqual([origin + "\0", `begin 7 ${token} 200 application/octet-stream\0 80000`,
		"write 65536", "write 65536", "write 3"]);
});

test("zero-length ranges finish at headers without reading a body", async () => {
	const f = fixture(() => ({ ...defaults, read() { throw Error("no body expected"); } }));
	f.state.length = 0;
	f.configure();
	f.emit();
	await Bun.sleep(0);
	expect(f.calls).toHaveLength(2);
	f.remove(7);
	expect(f.calls).toHaveLength(2);
});

test("CEF bootstrap supersession preserves the first bundled document only", async () => {
	const f = fixture();
	f.configure();
	f.event("started", "about:blank");
	f.event("committed", "about:blank");
	f.event("cancelled", "", "superseded");
	f.event("started");
	// A late blank commit can also overlap the first local navigation.
	f.event("redirected", "about:blank");
	f.event("committed", "about:blank");
	f.event("cancelled", "", "superseded");
	f.event("started");
	f.event("committed");
	f.emit();
	await Bun.sleep(0);
	expect(f.writes).toHaveLength(1);
	f.event("cancelled", "", "superseded");
	f.event("started");
	f.event("committed");
	f.emit();
	await Bun.sleep(0);
	expect(f.writes).toHaveLength(1);
});

test("real cancellations and failures revoke even before the document commits", async () => {
	for (const phase of ["cancelled", "failed"] as const) {
		for (const target of ["about:blank", "", url]) {
			const f = fixture();
			f.configure();
			f.event("started", target);
			f.event(phase, target);
			f.emit();
			await Bun.sleep(0);
			expect(f.calls).toEqual([origin + "\0"]);
		}
	}
});

test("native cancellation, load failure, navigation and teardown abort pending readers and ignore late completion", async () => {
	for (const reason of ["cancelled", "failed", "reload", "renderer-gone", "stop", "remove"] as const) {
		let done!: (value: Uint8Array) => void;
		let signal!: AbortSignal;
		const f = fixture(req => {
			signal = req.signal;
			return { ...defaults, read: () => new Promise(resolve => { done = resolve; }) };
		});
		f.configure();
		f.event("committed", "about:blank");
		f.event("started");
		f.event("committed");
		f.emit();
		await Bun.sleep(0);
		expect(signal.aborted).toBe(false);
		if (reason === "cancelled") f.emit("cancelled");
		else if (reason === "remove") f.remove(7);
		else if (reason === "stop") f.stop();
		else if (reason === "reload") f.event("started");
		else f.event(reason);
		await Promise.resolve();
		expect(signal.aborted).toBe(true);
		done(new Uint8Array(12));
		f.emit("writable");
		await Bun.sleep(0);
		expect(f.writes).toHaveLength(0);
		expect(f.calls.filter(c => c.startsWith("cancel"))).toHaveLength(reason === "cancelled" ? 0 : 1);
	}
});

test("failed reads, invalid metadata, oversized chunks and rejected writes cancel exactly once", async () => {
	for (const response of [
		{ status: 416 }, { mime: "text/plain;charset=utf-8" }, { total: -1 },
		{ read: () => new Uint8Array(0) }, { read: () => new Uint8Array(13) },
		{ read() { throw Error("read"); } }, {},
	]) {
		const f = fixture(() => ({ ...defaults, ...response }));
		f.state.write = 4;
		f.configure();
		f.emit();
		await Bun.sleep(0);
		f.remove(7);
		expect(f.calls.filter(c => c.startsWith("cancel"))).toEqual(["cancel " + token]);
	}
});

test("failure during deferral releases the writer without retrying", async () => {
	const f = fixture();
	f.state.write = 8;
	f.configure();
	f.emit();
	await Bun.sleep(0);
	f.event("failed");
	f.emit("writable");
	await Bun.sleep(0);
	expect(f.writes).toHaveLength(1);
	expect(f.calls.at(-1)).toBe("cancel " + token);
});
