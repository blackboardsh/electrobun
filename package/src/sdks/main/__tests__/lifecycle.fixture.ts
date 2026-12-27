import assert from "node:assert/strict";
import { mock } from "bun:test";

let decision: "allow" | "veto" | "throw" = "veto";
let emitted = 0;
let code: number | undefined = 4;
let state: number | undefined;
let calls = 0;
let last: string[] = [];
let hook = () => {};
mock.module("../events/eventEmitter", () => ({
	electrobunEventEmitter: {
		events: { app: { beforeQuit: () => ({ responseWasSet: true, response: { allow: decision === "allow" } }) } },
		emitEvent() {
			emitted++;
			hook();
			if (decision === "throw") throw new Error("listener failed");
		},
	},
}));
mock.module("../proc/native", () => ({
	native: {},
	hasNotificationCallbacks: false,
	ffi: {
		lifecycle: {
			getLoginItem(out: Uint32Array) {
				if (state !== undefined) out[0] = state;
				return code;
			},
			setLoginItem(enabled: boolean, out: Uint32Array) {
				out[0] = enabled ? 2 : 0;
				return code;
			},
			relaunchApproved(bytes: Uint8Array) {
				last = JSON.parse(new TextDecoder().decode(bytes));
				calls++;
				return code;
			},
		},
	},
}));

const utils = await import("../core/Utils");
assert.equal(utils.relaunch(["a"]), "cancelled");
assert.equal(emitted, 1);
assert.equal(calls, 0);
decision = "throw";
assert.throws(() => utils.relaunch([]), /listener failed/);
decision = "allow";
hook = () => { assert.equal(utils.relaunch(), "cancelled"); };
const args = ["", "--", "--same", "--same", "a b", "絵"];
assert.equal(utils.relaunch(args), "failed");
assert.deepEqual(last, args);
assert.equal(calls, 1);
assert.equal(emitted, 3);
code = undefined;
assert.equal(utils.relaunch(), "unavailable");
code = 2;
assert.equal(utils.relaunch(["ok"]), "denied");
for (const invalid of [["\0"], ["雪".repeat(22000)], new Array(4097).fill("")]) {
	assert.equal(utils.relaunch(invalid), "invalid_argument");
}
assert.equal(calls, 3);
assert.equal(emitted, 5);
const approval = utils.requestQuitApproval();
assert.ok(approval);
utils.cancelQuitApproval(approval);
assert.deepEqual(utils.setLoginItem(true), { status: "denied", state: "requires_approval" });
code = 0;
assert.deepEqual(utils.setLoginItem(false), { status: "ok", state: "disabled" });
assert.deepEqual(utils.getLoginItem(), { status: "failed", state: null });
state = 1;
assert.deepEqual(utils.getLoginItem(), { status: "ok", state: "enabled" });
state = 3;
assert.deepEqual(utils.getLoginItem(), { status: "ok", state: "not_found" });
code = undefined;
assert.deepEqual(utils.getLoginItem(), { status: "unavailable", state: null });

code = 0;
assert.equal(utils.relaunch(args), "ok");
assert.equal(utils.requestQuitApproval(), null);
assert.equal(utils.quit(), false);
assert.equal(utils.relaunch(args), "cancelled");
assert.equal(calls, 4);
assert.equal(emitted, 7);
process.exit(77); // Must leave Core in charge of the reserved relaunch code.
