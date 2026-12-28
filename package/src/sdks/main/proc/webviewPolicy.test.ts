import { expect, test } from "bun:test";
import type { Pointer } from "bun:ffi";
import { createWebviewPolicies, prepareWebviewPolicy, type WebviewMethod } from "./webviewPolicy";
import type { WebviewLifecycleEvent, WebviewLifecycleHandler } from "./webviewLifecycle";

const origin = "https://app.example.org";
const url = origin + "/page";
const policy = { origin, methods: { theme: () => "dark" } };

test("exact origins, known grants, explicit own methods and incompatible legacy options", () => {
	for (const bad of ["https://app.example.org/", "https://user@host", "https://host:443", "https://host:0",
		"http://a", "https://EXAMPLE", "views://host:300", "views://*", "https://a..b", "https://a\0b"]) {
		expect(() => prepareWebviewPolicy({ ...policy, origin: bad }, { url: bad })).toThrow("invalid_argument");
	}
	for (const bad of [{ url: origin + ".evil" }, { url: origin + "@evil.com" }, { url: url + "\0" },
		{ rpc: {} }, { preload: "init()" }, { html: "page" }, { sandbox: false },
		{ hostWebviewId: 3 }, { allowedProtocols: { appData: true } }]) {
		expect(() => prepareWebviewPolicy(policy, { url, ...bad })).toThrow("invalid_argument");
	}
	for (const bad of [{}, { grants: ["location"] }, { grants: ["camera", "camera"] },
		{ methods: Object.create(policy.methods) }, { methods: { "a/b": () => {} } },
		{ methods: Object.fromEntries(Array.from({ length: 65 }, (_, i) => [i, () => {}])) },
		{ methods: { theme: 5 } }, { methods: policy.methods, other: true }]) {
		expect(() => prepareWebviewPolicy({ origin, ...bad } as typeof policy, { url })).toThrow("invalid_argument");
	}
	for (const host of ["views://main", "https://foo:444"]) {
		expect(prepareWebviewPolicy({ origin: host, grants: ["microphone"] }, { url: host + "/page" }).origin).toBe(host);
	}
});

function fixture(handler: WebviewMethod) {
	let wake!: (id: number) => void;
	let observer: WebviewLifecycleHandler | undefined;
	const queue: string[] = [];
	const replies: unknown[][] = [];
	const token = Number.MAX_SAFE_INTEGER;
	const request = { origin, method: "theme", params: "light", requestId: token, webviewId: 7, documentEpoch: 1 };
	const api = createWebviewPolicies(() => ({
		electrobunConfigureWebviewPolicy(id, config, ptr) {
			expect(ptr).toBeTruthy();
			expect(JSON.parse(new TextDecoder().decode(config.slice(0, -1)))).toEqual({ origin, methods: ["theme"], grants: [] });
			wake(id);
			return 0;
		},
		electrobunReadWebviewRequest(_id, dst, _capacity, length) {
			if (!queue.length) return 8;
			const bytes = new TextEncoder().encode(queue.shift());
			dst.set(bytes);
			length[0] = bytes.length;
			return 0;
		},
		electrobunReplyWebviewRequest(id, req, ok, json) {
			replies.push([id, req, ok, new TextDecoder().decode(json)]);
			return 0;
		},
	}), listener => {
		observer = listener;
		return () => { observer = undefined; };
	}, cb => { wake = cb; return { ptr: 1 as Pointer }; });
	const methods = { theme: handler };
	api.configure(7, prepareWebviewPolicy({ origin, methods }, { url }));
	methods.theme = () => "overwritten";
	return { ...api, replies, queue, token,
		emit(overrides = {}) {
			queue.push(JSON.stringify({ ...request, ...overrides }));
			wake(7);
		},
		event(phase: WebviewLifecycleEvent["phase"]) {
			observer?.({ webviewId: 7, phase, documentEpoch: 300 } as WebviewLifecycleEvent);
		},
	};
}

test("only verified requests dispatch own handlers, with one bounded reply", async () => {
	const calls: unknown[] = [];
	const f = fixture((params, ctx) => {
		calls.push([params, ctx.method, ctx.origin]);
		return { theme: params };
	});
	f.queue.push("broken");
	for (const bad of [{ origin: origin + ".evil" }, { method: "toString" }, { webviewId: 9 },
		{ documentEpoch: 0 }, { requestId: 2 ** 53 }]) f.emit(bad);
	f.emit();
	f.emit();
	await Bun.sleep(0);
	expect(calls).toEqual([["light", "theme", origin]]);
	expect(f.replies).toEqual([[7, BigInt(f.token), true, '{"theme":"light"}\0']]);
});

test("errors and oversized or deep responses reveal no host details", async () => {
	for (const handler of [
		() => { throw Error("private"); }, () => 2n, () => "測".repeat(11000),
		() => Array.from({ length: 65 }).reduce<unknown>(value => [value], true),
	]) {
		const f = fixture(handler);
		f.emit();
		await Bun.sleep(0);
		expect(f.replies).toEqual([[7, BigInt(f.token), false, "null\0"]]);
	}
});

test("invalidating navigation, removal and shutdown abort outstanding work and suppress replies", async () => {
	for (const phase of ["started", "cancelled", "failed", "renderer-gone", "destroyed", "remove", "stop"] as const) {
		let signal!: AbortSignal;
		let complete!: () => void;
		const f = fixture((_params, ctx) => {
			signal = ctx.signal;
			return new Promise(resolve => { complete = () => resolve(42); });
		});
		f.emit();
		await Promise.resolve();
		f.event("blocked");
		f.event("committed");
		expect(signal.aborted).toBe(false);
		if (phase === "remove") f.remove(7);
		else if (phase === "stop") f.stop();
		else f.event(phase);
		expect(signal.aborted).toBe(true);
		complete();
		await Bun.sleep(0);
		expect(f.replies).toEqual([]);
	}
});

test("new policy epoch invalidates older work independently of the observer", async () => {
	const signals: AbortSignal[] = [];
	const f = fixture((_params, ctx) => {
		signals.push(ctx.signal);
		return ctx.documentEpoch;
	});
	f.emit();
	f.emit({ requestId: 2, documentEpoch: 2 });
	f.emit({ requestId: 3, documentEpoch: 1 });
	await Bun.sleep(0);
	expect(signals.map(s => s.aborted)).toEqual([true, false]);
	expect(f.replies).toEqual([[7, 2n, true, "2\0"]]);
});
