import assert from "node:assert/strict";
import { mock } from "bun:test";
import { createMenuActionScope, deserializeMenuAction, retainedMenuDataCount } from "../proc/menuActions";

type EncodedItem = { action?: string; role?: string; submenu?: EncodedItem[] };
let encodedMenu: EncodedItem[] = [];
let nativeCalls = 0;
let replacementOutcome: "success" | "false" | "throw" = "success";
let badge = "";
let progress = -1;
const hasFFI = process.argv[2] !== "--without-ffi";
mock.module("../proc/native", () => ({ hasFFI, native: null, hasNotificationCallbacks: false, ffi: {
	internal: { createMenuActionScope },
	request: {
		setDockMenu: ({ menuConfig }: { menuConfig: string }) => {
			nativeCalls++;
			if (replacementOutcome === "throw") throw new Error("Native replacement failed");
			if (replacementOutcome === "false") return false;
			encodedMenu = JSON.parse(menuConfig);
			return true;
		},
		requestDockAttention: ({ critical }: { critical: boolean }) => { nativeCalls++; return critical ? 42 : 7; },
		cancelDockAttention: ({ id }: { id: number }) => { nativeCalls++; return id === 42; },
		setAppAppearance: ({ mode }: { mode: number }) => { nativeCalls++; modes.push(mode); return true; },
		setDockBadge: ({ label }: { label: string }) => { nativeCalls++; badge = label; return true; },
		setDockProgress: (params: { progress: number }) => { nativeCalls++; progress = params.progress; return true; },
	},
} }));

const modes: number[] = [];
const Utils = await import("../core/Utils");
const Dock = await import("../core/Dock");
const { default: events } = await import("../events/eventEmitter");
Object.defineProperty(process, "platform", { configurable: true, value: "darwin" });
function checkUnsupported() {
	assert.equal(Dock.bounce(), -1);
	assert.equal(Dock.cancelBounce(42), false);
	assert.equal(Utils.setAppearance("dark"), false);
}
if (!hasFFI) {
	checkUnsupported();
	assert.equal(Dock.isSupported(), false);
	assert.equal(Dock.setMenu([{ label: "Unused", data: { document: "notes" } }]), false);
	assert.equal(Dock.setMenu(null), false);
	assert.equal(Dock.setBadge("3"), false);
	assert.equal(Dock.setProgress(0.5), false);
	assert.equal(Dock.setProgress(null), false);
	assert.equal(nativeCalls, 0);
	assert.equal(retainedMenuDataCount(), 0);
	console.log("Dock returns unsupported without native FFI");
	process.exit(0);
}
assert.equal(Dock.isSupported(), true);
assert.equal(Dock.bounce(), 7);
assert.equal(Dock.cancelBounce(Dock.bounce("critical")), true);
assert.throws(() => Dock.bounce("invalid" as never), TypeError);
assert.equal(Dock.cancelBounce(-1), false);
assert.equal(Dock.cancelBounce(0.5), false);
for (const mode of ["light", "dark", "system"] as const) assert.equal(Utils.setAppearance(mode), true);
assert.deepEqual(modes, [1, 2, 0]);
assert.throws(() => Utils.setAppearance("invalid" as never), TypeError);

const payload = { document: "notes" };
assert.equal(Dock.setMenu([
	{ label: "Recent", data: "unused parent", submenu: [{ label: "Notes", action: "open", data: payload }] },
	{ role: "quit", data: "unused role" },
]), true);
const parent = encodedMenu[0]!;
assert.equal(parent.action, undefined);
assert.equal(encodedMenu[1]!.role, "quit");
assert.equal(retainedMenuDataCount(), 1);
const oldAction = parent.submenu![0]!.action!;
assert.equal(deserializeMenuAction(oldAction).data, payload);
assert.equal(deserializeMenuAction(oldAction).data, payload);

for (const failure of ["false", "throw"] as const) {
	replacementOutcome = failure;
	const replace = () => Dock.setMenu([{ label: "New", action: "new", data: "new payload" }]);
	if (failure === "throw") assert.throws(replace, /Native replacement failed/);
	else assert.equal(replace(), false);
	assert.equal(retainedMenuDataCount(), 1);
	assert.equal(deserializeMenuAction(oldAction).data, payload);
}
replacementOutcome = "success";
for (let generation = 0; generation < 1000; generation++) {
	assert.equal(Dock.setMenu([{ label: "Current", action: "select", data: generation }]), true);
	assert.equal(retainedMenuDataCount(), 1);
	assert.equal(deserializeMenuAction(encodedMenu[0]!.action!).data, generation);
}
assert.equal(deserializeMenuAction(oldAction).stale, true);

let selections = 0;
const stop = Dock.on("dock-menu-clicked", (event) => {
	assert.equal(event.name, "dock-menu-clicked");
	assert.equal(event.data.action, "select");
	assert.equal(event.data.data, 999);
	selections++;
});
const decoded = deserializeMenuAction(encodedMenu[0]!.action!);
const event = events.events.app.dockMenuClicked(decoded);
events.emitEvent(event);
events.emitEvent(event);
assert.equal(selections, 2);
stop();
stop();
events.emitEvent(event);
assert.equal(selections, 2);

assert.equal(Dock.setBadge("3"), true);
assert.equal(badge, "3");
assert.equal(Dock.setBadge(""), true);
assert.equal(badge, "");
for (const value of [0, 0.5, 1]) {
	assert.equal(Dock.setProgress(value), true);
	assert.equal(progress, value);
}
assert.equal(Dock.setProgress(null), true);
assert.equal(progress, -1);
const callsBeforeInvalid = nativeCalls;
for (const value of [NaN, Infinity, -Infinity, -0.01, 1.01]) {
	assert.throws(() => Dock.setProgress(value), RangeError);
}
assert.equal(nativeCalls, callsBeforeInvalid);
assert.equal(Dock.setMenu(null), true);
assert.deepEqual(encodedMenu, []);
assert.equal(retainedMenuDataCount(), 0);
assert.equal(Dock.setMenu([]), true);

for (const platform of ["linux", "win32"]) {
	Object.defineProperty(process, "platform", { configurable: true, value: platform });
	const callsBeforeUnsupported = nativeCalls;
	checkUnsupported();
	assert.equal(Dock.isSupported(), false);
	assert.equal(Dock.setMenu([{ label: "Unused", data: payload }]), false);
	assert.equal(Dock.setMenu(null), false);
	assert.equal(Dock.setBadge("5"), false);
	assert.equal(Dock.setProgress(0.5), false);
	assert.equal(Dock.setProgress(null), false);
	assert.throws(() => Dock.setProgress(NaN), RangeError);
	assert.equal(nativeCalls, callsBeforeUnsupported);
	assert.equal(retainedMenuDataCount(), 0);
}
console.log("Dock SDK ownership, rollback, events, progress, and unsupported platforms passed");
