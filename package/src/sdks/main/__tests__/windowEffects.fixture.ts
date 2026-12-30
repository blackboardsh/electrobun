import assert from "node:assert/strict";
import { mock } from "bun:test";

const calls: unknown[] = [];
const scripts: string[] = [];
let accepted = true;
let point = [-1, 0, 0];
let windows = 0;
let close!: (event: { data: { id: number } }) => void;
mock.module("../core/BuildConfig", () => ({ BuildConfig: { getSync: () => ({ defaultRenderer: "native" }) } }));
mock.module("../proc/native", () => ({ ffi: {
	request: {
		setExitOnLastWindowClosed: () => {},
		createWindow: ({ hidden }: { hidden: boolean }) => { calls.push(["create", hidden]); return ++windows; },
		showWindow: ({ activate }: { activate: boolean }) => calls.push(["show", activate]),
	},
	windowEffects: {
		opacity: (_: number, value: number) => { calls.push(["alpha", value]); return accepted; },
		material: (_: number, value: string) => { calls.push(["material", value]); return accepted; },
		ignore: () => accepted,
		sample: (_: number, out: Float64Array) => { out.set(point); return true; },
	},
} }));
mock.module("../events/eventEmitter", () => ({ default: {
	on: (event: string, cb: typeof close) => { if (event === "close") close = cb; },
} }));
mock.module("../core/BrowserView", () => ({ BrowserView: class {
	id = 1;
	static getAll() { return []; }
	static getById() { return { executeJavascript: (script: string) => scripts.push(script) }; }
} }));
mock.module("../core/WGPUView", () => ({ WGPUView: class { static getAll() { return []; } } }));
const { BrowserWindow } = await import("../core/BrowserWindow");
const frame = { x: 0, y: 0, width: 200, height: 100 };
const win = new BrowserWindow({ frame, transparent: true, opacity: -1, backgroundMaterial: "vibrancy", activate: false });
assert.deepEqual(calls, [["create", true], ["alpha", 0], ["material", "vibrancy"], ["show", false]]);
assert.equal(win.backgroundMaterial, "vibrancy");
assert.equal(win.setOpacity(2), true);
assert.deepEqual(calls.pop(), ["alpha", 1]);
assert.throws(() => new BrowserWindow({ frame, opacity: NaN }), RangeError);
assert.equal(windows, 1);
calls.length = 0;
accepted = false;
const hidden = new BrowserWindow({ frame, transparent: true, hidden: true, backgroundMaterial: "mica" });
assert.equal(hidden.backgroundMaterial, "none");
assert.deepEqual(calls, [["create", true], ["material", "mica"]]);
assert.equal(win.setIgnoreMouseEvents(true, { forward: true }), false);
accepted = true;
assert.equal(win.setIgnoreMouseEvents(true, { forward: true }), true);
const tick = () => Bun.sleep(80);
await tick();
assert.equal(scripts.length, 0);
// Moving the window under a stationary cursor, then releasing a drag there.
point = [0.25, 0.5, 1];
await tick();
point[2] = 0;
await tick();
point[0] = 1;
await tick();
assert.equal(scripts.length, 3);
const events: string[] = [];
const target = { dispatchEvent: (event: { type: string }) => events.push(event.type) };
const page = { dispatchEvent: (event: { type: string }) => events.push("window:" + event.type) };
for (const script of scripts) {
	new Function("window", "document", "MouseEvent", "innerWidth", "innerHeight", script)(
		page, { elementFromPoint: () => target }, class { constructor(public type: string) {} }, 200, 100,
	);
}
assert.deepEqual(events, ["mousemove", "mousemove", "mouseleave", "window:mouseleave"]);
assert.equal(win.setIgnoreMouseEvents(false), true);
point[0] = 0.5;
await tick();
assert.equal(scripts.length, 3);
win.setIgnoreMouseEvents(true, { forward: true });
close({ data: { id: win.id } });
await tick();
assert.equal(scripts.length, 3);
