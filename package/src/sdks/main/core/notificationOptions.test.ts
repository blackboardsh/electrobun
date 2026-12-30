import { describe, expect, test } from "bun:test";
import EventEmitter from "node:events";
import applicationEvents from "../events/ApplicationEvents";
import {
	MAX_NOTIFICATION_BYTES,
	normalizeNotificationOptions,
	subscribeNotificationClicks,
	type NotificationData,
	type NotificationOptions,
} from "./notificationOptions";

describe("notification options", () => {
	test("keeps existing calls valid and generates independent identifiers", () => {
		const first = normalizeNotificationOptions({ title: "Complete" });
		const second = normalizeNotificationOptions({ title: "Complete" });
		expect(first).toEqual({
			id: first.id, title: "Complete", body: "", subtitle: "",
			silent: false, showWhenFocused: true,
		});
		expect(first.id).toMatch(/^[0-9a-f-]{36}$/);
		expect(second.id).not.toBe(first.id);
	});

	test("preserves metadata and explicit false values without retaining mutable references", () => {
		const data = { report: { id: 42 }, values: [null, false, "quote \" and newline\n"] };
		const result = normalizeNotificationOptions({
			title: "Report", id: "report-42", subtitle: "Ready", body: "Open it",
			data, silent: true, showWhenFocused: false,
		});
		data.report.id = 99;
		expect(JSON.parse(JSON.stringify(result))).toEqual({
			id: "report-42", title: "Report", subtitle: "Ready", body: "Open it",
			silent: true, showWhenFocused: false,
			data: { report: { id: 42 }, values: [null, false, "quote \" and newline\n"] },
		});
	});

	test("preserves null and prototype-like property names as metadata", () => {
		expect(normalizeNotificationOptions({ title: "Null", data: null }).data).toBeNull();
		const data = JSON.parse('{"__proto__":{"safe":true},"constructor":"value"}');
		const encoded = JSON.stringify(normalizeNotificationOptions({ title: "Object", data }).data);
		expect(JSON.parse(encoded)).toEqual(data);
	});

	test("permits shared subobjects without confusing them with cycles", () => {
		const shared = { value: 1 };
		expect(normalizeNotificationOptions({ title: "Shared", data: [shared, shared] }).data)
			.toEqual([{ value: 1 }, { value: 1 }]);
	});

	test("rejects values JSON would silently drop or alter", () => {
		const invalid = [
			{ value: undefined }, { value: () => {} }, { value: Symbol("x") },
			{ value: 1n }, { value: Number.NaN }, { value: Infinity },
			new Date(), new Map(), [undefined], new Array(2),
		];
		for (const data of invalid) {
			expect(() => normalizeNotificationOptions({ title: "Invalid", data: data as NotificationData })).toThrow();
		}
	});

	test("rejects getters and non-JSON array properties without invoking accessors", () => {
		let called = false;
		const data = Object.defineProperty({}, "hidden", {
			enumerable: true, get() { called = true; return "value"; },
		});
		expect(() => normalizeNotificationOptions({ title: "Getter", data })).toThrow();
		expect(called).toBe(false);
		const array = Object.assign([1], { extra: "lost" });
		expect(() => normalizeNotificationOptions({ title: "Array", data: array })).toThrow();
	});

	test("rejects cycles and excessive nesting", () => {
		const cyclic: { self?: unknown } = {};
		cyclic.self = cyclic;
		expect(() => normalizeNotificationOptions({ title: "Cycle", data: cyclic as NotificationData })).toThrow("cycles");
		let deep: NotificationData = null;
		for (let i = 0; i < 66; i++) deep = [deep];
		expect(() => normalizeNotificationOptions({ title: "Deep", data: deep })).toThrow("nested");
	});

	test("checks UTF-8 byte limits for identifiers and complete payloads", () => {
		expect(normalizeNotificationOptions({ title: "Id", id: "é".repeat(128) }).id.length).toBe(128);
		expect(() => normalizeNotificationOptions({ title: "Id", id: "é".repeat(129) })).toThrow("256");
		expect(() => normalizeNotificationOptions({ title: "Id", id: "" })).toThrow();
		const base = normalizeNotificationOptions({ title: "", id: "x" });
		const overhead = new TextEncoder().encode(JSON.stringify(base)).length;
		expect(() => normalizeNotificationOptions({ title: "a".repeat(MAX_NOTIFICATION_BYTES - overhead), id: "x" })).not.toThrow();
		expect(() => normalizeNotificationOptions({ title: "a".repeat(MAX_NOTIFICATION_BYTES - overhead + 1), id: "x" })).toThrow("64 KiB");
		expect(() => normalizeNotificationOptions({ title: "é".repeat(MAX_NOTIFICATION_BYTES / 2), id: "x" })).toThrow("64 KiB");
	});

	test("validates option types before crossing FFI", () => {
		for (const options of [null, { title: 1 }, { title: "a", body: false }, { title: "a", silent: "yes" }, { title: "a", showWhenFocused: 1 }]) {
			expect(() => normalizeNotificationOptions(options as unknown as NotificationOptions)).toThrow(TypeError);
		}
	});

	test("copies actions in order and keeps only their documented fields", () => {
		const actions = [{ id: "open", title: "Open", extra: 1 }, { id: "later", title: "Later" }];
		const result = normalizeNotificationOptions({ title: "Export", actions });
		actions[0]!.title = "Changed";
		expect(result.actions).toEqual([{ id: "open", title: "Open" }, { id: "later", title: "Later" }]);
	});

	test("rejects malformed, duplicate and reserved actions", () => {
		const action = { id: "a", title: "A" };
		for (const actions of [null, {}, "a", [null], new Array(1), [{ id: 1, title: "A" }], [{ id: "a" }]]) {
			expect(() => normalizeNotificationOptions({ title: "T", actions } as unknown as NotificationOptions)).toThrow(TypeError);
		}
		for (const actions of [
			[action, action], [{ id: "default", title: "A" }], [{ id: "", title: "A" }],
			[{ id: "a", title: "" }], [{ id: "é".repeat(129), title: "A" }],
		]) {
			expect(() => normalizeNotificationOptions({ title: "T", actions })).toThrow(RangeError);
		}
		expect(() => normalizeNotificationOptions({
			title: "T", actions: [{ id: "a", title: "a".repeat(MAX_NOTIFICATION_BYTES) }],
		})).toThrow("64 KiB");
	});
});

describe("notification click subscriptions", () => {
	test("delivers the event payload and removes only its own subscription", () => {
		const emitter = new EventEmitter();
		const first: unknown[] = [];
		const second: unknown[] = [];
		const unsubscribe = subscribeNotificationClicks(emitter, (value) => first.push(value));
		const unsubscribeSecond = subscribeNotificationClicks(emitter, (value) => second.push(value));
		const payload = { id: "report", data: { path: "/tmp/report.pdf" }, actionIdentifier: "default" };
		const event = applicationEvents.notificationClicked(payload);
		emitter.emit(event.name, event);
		expect(first).toEqual([payload]);
		expect(second).toEqual([payload]);
		unsubscribe();
		unsubscribe();
		emitter.emit(event.name, event);
		expect(first).toHaveLength(1);
		expect(second).toHaveLength(2);
		unsubscribeSecond();
		expect(emitter.listenerCount("notification-clicked")).toBe(0);
	});
});
