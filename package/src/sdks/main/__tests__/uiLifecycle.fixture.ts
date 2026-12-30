import type { NativeEvent } from "../ui/document";
import { mock } from "bun:test";
import { noWebviewLifecycle } from "./webviewLifecycle.fixture";
import { cleanup } from "../../../shared/warren/reactive";
import assert from "node:assert/strict";

let nextId = 0;
let nextView = 0;
let unmounts = 0;
let attach = true;
const destroyed: number[] = [];
mock.module("../proc/native", () => ({
	...noWebviewLifecycle,
	ffi: { moveView() {}, request: {
		createWindow: () => 5,
		createWGPUView: () => ++nextView,
		getWGPUViewPointer: () => 1,
		wgpuViewRemove() {},
		setExitOnLastWindowClosed() {},
	} },
}));

mock.module("../webGPU", () => ({ native: {} }));
mock.module("../ui/ffi", () => ({
	isNativeUIAvailable: () => true,
	createWithTextRenderer: (ptr: number) => ptr ? ++nextId : 0,
	uiLib: () => ({
		ebui_create: () => ++nextId,
		ebui_bind_client_id() {},
		ebui_body: () => 1,
		ebui_attach_wgpu_view: () => attach,
		ebui_set_wakeup() {},
		ebui_set_transparent() {},
		ebui_add_stylesheet: () => 1,
		ebui_detach_view() {},
		ebui_destroy(id: number) { destroyed.push(id); },
		ebui_apply() {},
		ebui_pending_events: () => 0,
	}),
}));

const { WGPUView } = await import("../core/WGPUView");
const { GpuWindow } = await import("../core/GpuWindow");
const { UI, UIDocument, registerUIRoot } = await import("../ui/index");
const { default: events } = await import("../events/eventEmitter");

const view = new WGPUView({ windowId: 2 });
const ui = new UI(view);
function app() {
	cleanup(() => { unmounts++; });
	return "Hello";
}
const unmount = ui.render(app);
const event = events.events.window.close({ id: 1 });
events.emitEvent(event, 1);
events.emitEvent(event);
assert.equal(view.isRemoved, false);
assert.deepEqual(destroyed, []);
assert.equal(events.listenerCount("close-1"), 0);
view.remove();
assert.equal(unmounts, 1);
unmount();
ui.destroy();
assert.equal(unmounts, 1);
assert.deepEqual(destroyed, [ui.id]);

const window = new GpuWindow({ frame: { width: 100, height: 100, x: 0, y: 0 } });
const baseline = events.listenerCount("close-5");
const explicit = new UI(window);
assert.equal(events.listenerCount("close-5"), baseline);
explicit.destroy();
assert.equal(events.listenerCount("close-5"), baseline);
const automatic = new UI(window);
const moved = window.wgpuView;
moved.moveToWindow({ id: 6 });
events.emitEvent(events.events.window.close({ id: 5 }), 5);
events.emitEvent(events.events.window.close({ id: 5 }));
assert.deepEqual(destroyed, [ui.id, explicit.id]);
assert.equal(moved.isRemoved, false);
events.emitEvent(events.events.window.close({ id: 6 }));
assert.deepEqual(destroyed, [ui.id, explicit.id, automatic.id]);
assert.equal(events.listenerCount("close-5"), baseline);

const tag = new WGPUView({ windowId: 3 });
const registration = registerUIRoot("test", {}, app);
events.emit("ui-tag-mount", { name: "test", id: tag.id });
tag.remove();
assert.equal(unmounts, 2);
registration.dispose();
assert.equal(unmounts, 2);
assert.equal(destroyed.length, 4);

attach = false;
assert.throws(() => new UI({ ptr: 1 }), /could not attach/);
assert.equal(destroyed.length, 5);

let renderers = 0;
const disposed: number[] = [];
const createTextRenderer = () => {
	const ptr = ++renderers;
	return { ptr: ptr as any, dispose() { disposed.push(ptr); } };
};
assert.throws(() => new UI({ ptr: 1 }, { createTextRenderer }), /could not attach/);
assert.deepEqual(disposed, [1]);
attach = true;
const first = new UI({ ptr: 1 }, { createTextRenderer });
const second = new UI({ ptr: 2 }, { createTextRenderer });
second.destroy();
second.destroy();
assert.deepEqual(disposed, [1, 3]);
first.destroy();
assert.deepEqual(disposed, [1, 3, 2]);
assert.throws(() => new UI({ ptr: 1 }, {
	createTextRenderer: () => ({ ptr: 0 as any, dispose() { disposed.push(4); } }),
}), /failed to create/);
assert.deepEqual(disposed, [1, 3, 2, 4]);

const doc = new UIDocument(99);
const listening = (doc as unknown as { listening: Map<number, WeakRef<object>> }).listening;
const panel = doc.body.appendChild(doc.createElement("div"));
const input = panel.appendChild(doc.createElement("input"));
const noop = () => {};
input.addEventListener("input", noop);
input.value = "example";
assert.equal(doc.valueCache.size, 1);
doc.flush();
const listener = { handleEvent: noop };
input.addEventListener("mousedown", listener);
input.addEventListener("pointerdown", noop);
input.removeEventListener("mousedown", listener);
assert.equal(doc.buf.len, 6); // Only one native listen and no unlisten yet.
assert.equal(doc.buf.bytes[0], 10);
panel.remove();
assert.equal(doc.valueCache.size, 0);
doc.body.appendChild(panel);
assert.equal(listening.get(input.id)?.deref(), input);
doc.flush();
input.removeEventListener("input", noop);
doc.flush();
input.removeEventListener("pointerdown", noop);
assert.equal(doc.buf.len, 6);
assert.equal(doc.buf.bytes[0], 11);
assert.equal(listening.size, 0);
for (const type of ["input", "change"]) {
	input.addEventListener(type, noop);
	const edit = { data: "original" } as NativeEvent;
	input.fire(type, edit);
	doc.flush();
	input.value = "original";
	assert.equal(doc.buf.len, 0); // Controlled echoes must not overwrite newer typing.
	input.removeEventListener(type, noop);
	doc.flush();
	input.fire(type, edit); // A late event must not repopulate the cache.
	assert.equal(doc.valueCache.size, 0);
	// Native edits now happen without sending any events to JS.
	input.value = "original";
	assert.equal(doc.buf.bytes[0], 13);
	assert.ok(doc.buf.len > 0);
	doc.flush();
	input.value = "original";
	assert.ok(doc.buf.len > 0);
	input.addEventListener(type, noop);
	doc.flush();
	input.value = "original";
	assert.ok(doc.buf.len > 0);
	input.removeEventListener(type, noop);
}
for (let i = 0; i < 10000; i++) {
	const el = doc.body.appendChild(doc.createElement("input"));
	el.addEventListener("input", noop);
	el.value = String(i);
	el.removeEventListener("input", noop);
	el.remove();
}
doc.flush();
assert.equal(doc.valueCache.size, 0);
assert.equal(listening.size, 0);
doc.dispose();
console.log("PASS GPU UI lifecycle");
