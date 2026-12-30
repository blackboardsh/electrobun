import { mock } from "bun:test";
import assert from "node:assert/strict";

const messages: unknown[] = [];
const pending: Array<(id: number) => void> = [];
mock.module("../internalRpc", () => ({
	send: (...args: unknown[]) => messages.push(args),
	request: () => new Promise<number>(resolve => pending.push(resolve)),
}));

let next = 0;
const frames = new Map<number, () => void>();
Object.assign(globalThis, {
	window: { __electrobunWebviewId: 7, __electrobunWindowId: 3 },
	HTMLElement: class {
		isConnected = true;
		getAttribute() { return null; }
		hasAttribute() { return false; }
		getBoundingClientRect() { return { x: 0, y: 0, width: 80, height: 50 }; }
		focus() {}
		blur() {}
	},
	requestAnimationFrame: (fn: () => void) => { frames.set(++next, fn); return next; },
	cancelAnimationFrame: (id: number) => frames.delete(id),
});
const { ElectrobunWebviewTag, webviewRegistry } = await import("../webviewTag");
const tag = new ElectrobunWebviewTag();
tag.setupObservers = () => {};
tag.connectedCallback();
tag.connectedCallback();
await Bun.sleep(80);
assert.equal(pending.length, 1);
assert.equal(frames.size, 0);
tag.disconnectedCallback();
tag.connectedCallback();
frames.get(next)!();
tag.focus();
pending[1]!(22);
await Promise.resolve();
pending[0]!(21);
await Promise.resolve();
tag.blur();
assert.equal(tag.webviewId, 22);
assert.deepEqual(Object.keys(webviewRegistry), ["22"]);
assert.deepEqual(messages, [
	["webviewTagFocus", { id: 22, host: false }],
	["webviewTagRemove", { id: 21 }],
	["webviewTagFocus", { id: 22, host: true }],
]);
tag.disconnectedCallback();
tag.connectedCallback();
tag.disconnectedCallback();
await Bun.sleep(80);
assert.equal(pending.length, 2);
assert.equal(tag.webviewId, null);
assert.deepEqual(Object.keys(webviewRegistry), []);
