import { expect, test } from "bun:test";
import type { Pointer } from "bun:ffi";
import { createTrayControls, type TrayClick } from "./trayControls";

function fixture() {
	let dispatch!: (id: number, payload: Pointer) => void;
	let payload = "";
	const calls: unknown[][] = [];
	const state = { inline: false, status: 0, consumed: 0, callbacks: 0, bounds: [-234.5, 8, 20, 20] };
	const api = createTrayControls({
		tooltip(id, bytes) {
			calls.push(["tooltip", id, new TextDecoder().decode(bytes)]);
			return state.status;
		},
		trigger(id, mask) { calls.push(["trigger", id, mask]); return state.status; },
		click(id, ptr) {
			calls.push(["click", id, ptr]);
			if (state.inline && ptr) {
				payload = '{"button":1,"modifiers":0}';
				dispatch(id, 101 as Pointer);
			}
			return state.status;
		},
		popup(...args) { calls.push(["popup", ...args]); return state.status; },
		update: () => undefined,
		bounds(_id, out) { out.set(state.bounds); return state.status; },
		popupBounds(id, width, height, gap, out) {
			calls.push(["bounds", id, width, height, gap]);
			out.set([-390, 28 + gap, width, height]);
			return state.status;
		},
	}, fn => {
		dispatch = fn;
		state.callbacks++;
		return { ptr: 42 as Pointer };
	}, () => {
		state.consumed++;
		return payload;
	});
	return {
		...api, calls, state,
		send(id: number, message: string) {
			payload = message;
			dispatch(id, 100 as Pointer);
		},
	};
}

test("tooltips are bounded NUL-terminated UTF-8 and unsupported updates are independent", () => {
	const tray = fixture();
	expect(tray.updateMenu(4, "[]")).toBe("unavailable");
	expect(tray.setTooltip(0, "x")).toBe("invalid_handle");
	for (const text of ["a\0b", "\ud800", "🐱".repeat(1025)]) {
		expect(tray.setTooltip(4, text)).toBe("invalid_argument");
	}
	expect(tray.setTooltip(4, "Ω")).toBe("ok");
	expect(tray.setTooltip(4, "")).toBe("ok");
	expect(tray.calls).toEqual([["tooltip", 4, "Ω\0"], ["tooltip", 4, "\0"]]);
});

test("popup and menu trigger modes preserve exact global coordinates", () => {
	const tray = fixture();
	for (const mode of ["default", "left", "right", "both", "manual"] as const) {
		expect(tray.setMenuTrigger(3, mode)).toBe("ok");
	}
	expect(tray.popupMenu(3, "tray")).toBe("ok");
	expect(tray.popupMenu(3, "cursor")).toBe("ok");
	expect(tray.popupMenu(3, { x: -123.5, y: -90 })).toBe("ok");
	expect(tray.popupMenu(3, { x: NaN, y: 1 })).toBe("invalid_argument");
	expect(tray.calls).toEqual([
		...[0, 1, 2, 3, 4].map(mode => ["trigger", 3, mode]),
		["popup", 3, 0, 0, 0], ["popup", 3, 1, 0, 0], ["popup", 3, 2, -123.5, -90],
	]);
});

test("bounds only surface complete visible native geometry", () => {
	const tray = fixture();
	expect(tray.getVisibleBounds(1)).toEqual({ status: "ok", bounds: { x: -234.5, y: 8, width: 20, height: 20 } });
	expect(tray.getPopupBounds(1, 120, 60, 4)).toEqual({ status: "ok", bounds: { x: -390, y: 32, width: 120, height: 60 } });
	expect(tray.getPopupBounds(1, 0, 60, 4)).toEqual({ status: "invalid_argument" });
	expect(tray.getPopupBounds(1, 120, 60, -1)).toEqual({ status: "invalid_argument" });
	tray.state.bounds = [1, 2];
	expect(tray.getVisibleBounds(1)).toEqual({ status: "failed" });
	tray.state.status = 1;
	expect(tray.getVisibleBounds(1)).toEqual({ status: "unavailable" });
});

test("every owned click is consumed once including malformed payloads and late callbacks", () => {
	const tray = fixture();
	const seen: TrayClick[] = [];
	const raw = '{"button":2,"modifiers":9}';
	expect(tray.setClickHandler(1, event => seen.push(event))).toBe("ok");
	expect(tray.setClickHandler(2, () => { throw Error("stub"); })).toBe("ok");
	tray.state.status = 8;
	expect(tray.setClickHandler(1, null)).toBe("would_block");
	tray.send(1, raw);
	tray.send(1, "malformed");
	tray.send(1, '{"button":2,"modifiers":16}');
	tray.send(2, raw);
	tray.remove(1);
	tray.send(1, raw);
	tray.state.status = 0;
	expect(tray.setClickHandler(2, null)).toBe("ok");
	tray.send(2, raw);
	tray.setClickHandler(3, event => seen.push(event));
	tray.stop();
	tray.send(3, raw);
	expect(tray.calls.at(-1)).toEqual(["click", 3, null]);
	expect(seen).toEqual([{ id: 1, button: "right", modifiers: 9 }]);
	expect(tray.state.callbacks).toBe(1);
	expect(tray.state.consumed).toBe(7);
});


test("inline activations select only the accepted handler after installation", async () => {
	const tray = fixture();
	tray.state.inline = true;
	const seen: string[] = [];
	expect(tray.setClickHandler(5, () => seen.push("first"))).toBe("ok");
	await Promise.resolve();
	tray.state.status = 8;
	expect(tray.setClickHandler(5, () => seen.push("rejected"))).toBe("would_block");
	await Promise.resolve();
	expect(seen).toEqual(["first", "first"]);
	expect(tray.state.consumed).toBe(2);
});
