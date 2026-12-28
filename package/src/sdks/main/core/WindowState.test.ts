import { expect, test } from "bun:test";
import { DesktopError } from "../proc/windowDisplay";
import { WindowState } from "./WindowState";

const normal = { x: -1010.5, y: -120, width: 900, height: 600 };
const label = "editor/雪";

test("normal bounds survive maximize, minimize, fullscreen and rejected frames", () => {
	const frame = { ...normal };
	const state = new WindowState(label, frame);
	frame.x = 99;
	state.observe("maximized", frame);
	state.observe("minimized", { ...frame, width: 0 });
	state.observe("fullscreen", { ...frame, width: 1920 });
	expect(() => state.observe("normal", { ...frame, height: NaN })).toThrow();
	const record = state.encode();
	expect(JSON.parse(record)).toEqual({ schemaVersion: 1, label, normalBounds: normal, maximized: true });
	const saved = WindowState.decode(label, record)!;
	saved.observe("normal", frame);
	expect(JSON.parse(saved.encode())).toMatchObject({ normalBounds: frame, maximized: false });
});

test("restore chooses a current display, preserves logical fractions and fits the whole window", () => {
	const state = WindowState.decode(label, '{"schemaVersion":1,"label":"editor/雪","normalBounds":{"x":-1010.5,"y":-120,"width":900,"height":600},"maximized":true}')!;
	expect(state.fit({ x: -1440, y: -340, width: 1440, height: 900 })).toEqual({ frame: normal, maximized: true });
	const workArea = { x: 0, y: 32, width: 800, height: 500 };
	const displays = [{ id: 99, scaleFactor: 2, isPrimary: true, workArea, bounds: { ...workArea, y: 0, height: 532 } }];
	const placed = state.restore({ bestDisplay: (rect, snapshot) => {
		expect(rect).toEqual(normal);
		expect(snapshot).toBe(displays);
		return displays[0]!;
	} }, displays);
	expect(placed).toEqual({ frame: workArea, maximized: true });
	expect(state.restore({ bestDisplay: () => null })).toBeNull();
	expect(state.restore({ bestDisplay: () => { throw new DesktopError("unavailable"); } })).toBeNull();
	expect(() => state.restore({ bestDisplay: () => { throw new Error("unexpected"); } })).toThrow("unexpected");
	expect(state.fit({ x: -1440, y: -320, width: 1200, height: 700 }).frame).toEqual({ ...normal, x: -1140, y: -220 });
});

test("truncated, oversized and wrong-label records cannot change app defaults", () => {
	const record = { schemaVersion: 1, label, normalBounds: normal, maximized: false };
	for (const invalid of [
		{ schemaVersion: 2 }, { label: "other" }, { maximized: 1 }, { normalBounds: { x: 1, y: 2 } },
		{ normalBounds: { ...normal, width: "100" } }, { normalBounds: { ...normal, height: 0 } },
		{ normalBounds: { ...normal, width: true } }, { normalBounds: { ...normal, height: true } },
		{ padding: "雪".repeat(1400) },
	]) expect(WindowState.decode(label, JSON.stringify({ ...record, ...invalid }))).toBeNull();
	expect(WindowState.decode(label, "{")).toBeNull();
	for (const invalid of ["", "abc\0", "\ud800", "📖".repeat(65)]) {
		expect(() => new WindowState(invalid, normal)).toThrow();
	}
});
