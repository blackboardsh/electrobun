import { expect, test } from "bun:test";
import type { Pointer } from "bun:ffi";
import { resolve } from "node:path";
import type { SaveAsOptions, SaveAsResult } from "./saveAs";
import { createWebviewOutput } from "./webviewOutput";

const view = { id: 17, windowId: 5, isRemoved: false };
const page = { width: 612, height: 792, marginLeft: 36, marginRight: 36, marginTop: 36, marginBottom: 36 };
const pdf = resolve("my résumé.PDF");
const png = resolve("screen 絵.png");
const token = 0xf00000000000001bn;

function fixture() {
	const state = {
		flags: 31, start: 0, result: 0, inline: false, waitForAbort: false, available: true,
		documents: true, capture: 0, document: 0xf000000000000021n, selection: png,
	};
	const calls: string[] = [];
	const starts: unknown[] = [];
	const dialogs: SaveAsOptions[] = [];
	let notify!: () => void;
	const guarded: bigint[] = [];
	const start = (id: number, kind: number, path: Uint8Array | null, config: Uint8Array | null, out: BigUint64Array) => {
		const decode = (bytes: Uint8Array | null) => bytes ? new TextDecoder().decode(bytes) : null;
		starts.push({ id, kind, path: decode(path), config: config ? JSON.parse(decode(config)!.slice(0, -1)) : null });
		if (state.inline) notify();
		if (!state.start) out[0] = token;
		return state.start;
	};
	const output = createWebviewOutput(() => state.available ? {
		electrobunWebviewOutputCapabilities(id, flags) {
			expect(id).toBe(view.id);
			flags[0] = state.flags;
			return 0;
		},
		electrobunStartWebviewOutputWithWake(id, kind, path, config, _cb, out) {
			return start(id, kind, path, config, out);
		},
		electrobunReadWebviewOutput(id, t) {
			expect([id, t]).toEqual([view.id, token]);
			calls.push("read");
			return state.result;
		},
		electrobunCancelWebviewOutput(_id, t) {
			expect(t).toBe(token);
			calls.push("cancel");
			if (state.result === 8) state.result = 3;
			return 0;
		},
		electrobunReleaseWebviewOutput(_id, t) {
			expect(t).toBe(token);
			calls.push("release");
			return 0;
		},
	} : undefined, async options => {
		dialogs.push(options);
		if (state.waitForAbort) return new Promise<SaveAsResult>(resolve => {
			options.signal?.addEventListener("abort", () => resolve({ status: "cancelled" }));
		});
		return { status: "ok", path: state.selection };
	}, wake => { notify = wake; return { ptr: 1 as Pointer }; }, () => state.documents ? {
		electrobunGetWebviewOutputDocument(id, ticket) {
			expect(id).toBe(view.id);
			ticket[0] = state.document;
			return state.capture;
		},
		electrobunStartWebviewOutputForDocumentWithWake(id, document, kind, path, config, _cb, out) {
			guarded.push(document);
			if (document !== state.document) return 3;
			return start(id, kind, path, config, out);
		},
	} : undefined);
	return { output, state, starts, calls, dialogs, guarded, wake: () => notify() };
}

test("inline completion and late wakes preserve opaque tokens and release once", async () => {
	const f = fixture();
	f.state.inline = true;
	expect(await f.output.run(view, 2, { path: pdf, page })).toEqual({ status: "ok", path: pdf });
	f.wake();
	await Promise.resolve();
	expect(f.calls).toEqual(["read", "release"]);
	expect(f.starts).toEqual([{ id: 17, kind: 2, path: pdf + "\0", config: page }]);
	f.state.flags = 33;
	expect(f.output.capabilities(view)).toEqual({
		print: true, printLaunchOnly: true, png: false, pdf: false, printPageSettings: false, pdfPageSettings: false,
	});
	expect(await f.output.run(view, 1, {})).toEqual({ status: "ok" });
	expect(f.starts[1]).toEqual({ id: 17, kind: 1, path: null, config: null });
});

test("Save As binds the owning window and matching extension before viewport capture", async () => {
	const f = fixture();
	expect(await f.output.run(view, 4, { saveAs: { filename: "file.png" } })).toEqual({ status: "ok", path: png });
	expect(f.dialogs[0]).toMatchObject({ windowId: 5, extensions: ["png"], filename: "file.png" });
	expect(f.starts).toEqual([{ id: 17, kind: 4, path: png + "\0", config: null }]);
	f.state.waitForAbort = true;
	const task = f.output.run(view, 2, { saveAs: {} });
	f.output.close(view.id);
	expect(await task).toEqual({ status: "invalid_handle" });
	expect(f.dialogs[1]?.signal?.aborted).toBe(true);
	expect(f.starts).toHaveLength(1);
});

test("rejects malformed or unsupported output before opening a dialog or submitting", async () => {
	const f = fixture();
	for (const path of ["relative.pdf", png, pdf + "\0.pdf"]) {
		expect((await f.output.run(view, 2, { path })).status).toBe("invalid_argument");
	}
	for (const width of [0, NaN, Infinity, 72, 14401]) {
		expect((await f.output.run(view, 2, { saveAs: {}, page: { ...page, width } })).status).toBe("invalid_argument");
	}
	expect((await f.output.run(view, 4, { path: png, page })).status).toBe("invalid_argument");
	f.state.flags = 3;
	expect((await f.output.run(view, 4, { saveAs: {} })).status).toBe("unavailable");
	expect((await f.output.run(view, 2, { saveAs: {}, page })).status).toBe("unavailable");
	f.state.available = false;
	expect(f.output.capabilities(view)).toBeNull();
	expect((await f.output.run(view, 1, {})).status).toBe("unavailable");
	expect(f.dialogs).toEqual([]);
	expect(f.starts).toEqual([]);
});

test("handles spurious wakes, busy views and abort racing completed output", async () => {
	const f = fixture();
	f.state.result = 8;
	const controller = new AbortController();
	const task = f.output.run(view, 2, { path: pdf, signal: controller.signal });
	expect((await f.output.run(view, 1, {})).status).toBe("would_block");
	f.wake();
	f.wake();
	await Promise.resolve();
	expect(f.calls).toEqual(["read", "read"]);
	f.state.result = 0;
	controller.abort();
	expect(await task).toEqual({ status: "ok", path: pdf });
	expect(f.calls.slice(2)).toEqual(["cancel", "read", "release"]);
	expect((await f.output.run(view, 1, { signal: controller.signal })).status).toBe("cancelled");
});

test("wakes resolve native failures and shutdown cancels outstanding work", async () => {
	const f = fixture();
	f.state.result = 8;
	const task = f.output.run(view, 4, { path: png });
	f.state.result = 2;
	f.wake();
	expect(await task).toEqual({ status: "denied" });
	f.state.result = 8;
	const pending = f.output.run(view, 1, {});
	f.output.stop();
	f.wake();
	expect(await pending).toEqual({ status: "closed" });
	expect(f.calls).toEqual(["read", "read", "release", "read", "cancel", "read", "release"]);
	expect(await f.output.run(view, 1, {})).toEqual({ status: "closed" });
});

test("start failures never cancel or release an unowned token", async () => {
	const f = fixture();
	f.state.start = 2;
	expect(await f.output.run(view, 2, { path: pdf })).toEqual({ status: "denied" });
	f.wake();
	await Promise.resolve();
	expect(f.calls).toEqual([]);
	f.state.start = 0;
	f.state.result = 8;
	const controller = new AbortController();
	const task = f.output.run(view, 4, { path: png, signal: controller.signal });
	controller.abort();
	expect(await task).toEqual({ status: "cancelled" });
	expect(f.calls).toEqual(["read", "cancel", "read", "release"]);
});

test("a same-URL reload while choosing a PDF or PNG never exports the replacement document", async () => {
	for (const kind of [2, 4] as const) {
		const f = fixture();
		const current = { ...view, url: "views://app/statement" };
		const original = f.state.document;
		f.state.selection = kind === 2 ? pdf : png;
		const task = f.output.run(current, kind, { saveAs: {} });
		expect(f.dialogs).toHaveLength(1);
		// Same view and URL, different committed document. These two ticket
		// values even compare equal if converted to a JS Number.
		f.state.document++;
		expect(await task).toEqual({ status: "cancelled" });
		expect(f.guarded).toEqual([original]);
		expect(f.starts).toEqual([]);
		expect(f.calls).toEqual([]);
		expect(await f.output.run(current, kind, { saveAs: {} })).toEqual({ status: "ok", path: f.state.selection });
		expect(f.guarded).toEqual([original, original + 1n]);
		expect(f.starts).toHaveLength(1);
		expect(f.calls).toEqual(["read", "release"]);
	}
});

test("Save As fails closed before the dialog if document identity is unavailable or unstable", async () => {
	const f = fixture();
	f.state.documents = false;
	expect(await f.output.run(view, 2, { saveAs: {} })).toEqual({ status: "unavailable" });
	f.state.documents = true;
	f.state.capture = 8;
	expect(await f.output.run(view, 4, { saveAs: {} })).toEqual({ status: "would_block" });
	f.state.capture = 0;
	f.state.document = 0n;
	expect(await f.output.run(view, 4, { saveAs: {} })).toEqual({ status: "failed" });
	expect(f.dialogs).toEqual([]);
	expect(f.starts).toEqual([]);
	f.state.documents = false;
	expect(await f.output.run(view, 2, { path: pdf })).toEqual({ status: "ok", path: pdf });
	expect(await f.output.run(view, 1, {})).toEqual({ status: "ok" });
});
