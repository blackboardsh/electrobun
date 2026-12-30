import { afterEach, describe, expect, test } from "bun:test";
import { overlayClipMasks, selectorMasks } from "./overlayClip";
import type { Rect } from "./overlaySync";

const originalWindow = Object.getOwnPropertyDescriptor(globalThis, "window");
afterEach(() => {
	if (originalWindow) Object.defineProperty(globalThis, "window", originalWindow);
	else Reflect.deleteProperty(globalThis, "window");
});

function environment(width = 800, height = 600) {
	Object.defineProperty(globalThis, "window", { configurable: true, value: {
		innerWidth: width, innerHeight: height,
		getComputedStyle: (element: any) => element.style,
	} });
}

function box(rect: Rect, options: {
	parent?: HTMLElement; overflowX?: string; overflowY?: string;
	border?: number; contain?: string; scale?: number;
} = {}): HTMLElement {
	const border = options.border ?? 0;
	const scale = options.scale ?? 1;
	return {
		parentElement: options.parent ?? null,
		getBoundingClientRect: () => rect,
		clientLeft: border, clientTop: border,
		clientWidth: rect.width / scale - border * 2,
		clientHeight: rect.height / scale - border * 2,
		offsetWidth: rect.width / scale, offsetHeight: rect.height / scale,
		style: { overflowX: options.overflowX ?? "visible", overflowY: options.overflowY ?? "visible", contain: options.contain ?? "none" },
	} as unknown as HTMLElement;
}

function isMasked(masks: Rect[], x: number, y: number) {
	return masks.some(rect => x >= rect.x && y >= rect.y && x < rect.x + rect.width && y < rect.y + rect.height);
}

describe("native overlay CSS clipping", () => {
	test("nested scrollers mask overflow without changing the native viewport size", () => {
		environment();
		const outer = box({ x: 50, y: 50, width: 120, height: 100 }, { overflowX: "hidden", overflowY: "hidden", border: 5 });
		const inner = box({ x: 40, y: 80, width: 200, height: 50 }, { parent: outer, overflowY: "clip" });
		const frame = { x: 10, y: 20, width: 300, height: 200 };
		const masks = overlayClipMasks(box(frame, { parent: inner }), frame, []);
		expect(isMasked(masks, 44, 70)).toBe(true);
		expect(isMasked(masks, 46, 59)).toBe(true);
		expect(isMasked(masks, 46, 61)).toBe(false);
		expect(isMasked(masks, 154, 109)).toBe(false);
		expect(isMasked(masks, 156, 109)).toBe(true);
		expect(isMasked(masks, 154, 111)).toBe(true);
		expect(frame).toEqual({ x: 10, y: 20, width: 300, height: 200 });
	});

	test("an axis with visible overflow is not clipped to the ancestor box", () => {
		environment();
		const frame = { x: 0, y: 0, width: 100, height: 100 };
		const parent = box({ x: 20, y: 20, width: 40, height: 40 }, { overflowX: "clip" });
		const masks = overlayClipMasks(box(frame, { parent }), frame, []);
		expect(isMasked(masks, 30, 5)).toBe(false);
		expect(isMasked(masks, 30, 95)).toBe(false);
		expect(isMasked(masks, 10, 30)).toBe(true);
	});

	test("viewport clipping composes with custom masks without overlapping the clip strips", () => {
		environment(100, 100);
		const frame = { x: -20, y: -10, width: 160, height: 140 };
		const masks = overlayClipMasks(box(frame), frame, [{ x: 0, y: 0, width: 40, height: 40 }]);
		expect(isMasked(masks, 30, 20)).toBe(true);
		expect(isMasked(masks, 50, 20)).toBe(false);
		expect(isMasked(masks, 119, 109)).toBe(false);
		expect(isMasked(masks, 121, 109)).toBe(true);
		expect(isMasked(masks, 119, 111)).toBe(true);
		for (let i = 0; i < masks.length; i++) {
			for (let j = i + 1; j < masks.length; j++) {
				const a = masks[i]!, b = masks[j]!;
				expect(a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height && b.y < a.y + a.height).toBe(false);
			}
		}
	});

	test("fully scrolled-out views are masked and axis-aligned scaling includes borders", () => {
		environment();
		const frame = { x: 0, y: 0, width: 200, height: 200 };
		const parent = box({ x: 40, y: 60, width: 100, height: 100 }, { scale: 2, border: 5, overflowX: "auto", overflowY: "auto" });
		let masks = overlayClipMasks(box(frame, { parent }), frame, []);
		expect(isMasked(masks, 49, 80)).toBe(true);
		expect(isMasked(masks, 51, 71)).toBe(false);
		expect(isMasked(masks, 131, 80)).toBe(true);
		const outside = { ...frame, x: 400 };
		masks = overlayClipMasks(box(outside, { parent }), outside, []);
		expect(masks).toEqual([{ x: 0, y: 0, width: 200, height: 200, fullCover: true }]);
	});

	test("clipping traverses a shadow host and paint containment", () => {
		environment();
		const frame = { x: 0, y: 0, width: 100, height: 100 };
		const host = box({ x: 20, y: 20, width: 60, height: 60 }, { contain: "layout paint" });
		const child = box(frame);
		Object.assign(child, { getRootNode: () => ({ host }) });
		const masks = overlayClipMasks(child, frame, []);
		expect(isMasked(masks, 10, 50)).toBe(true);
		expect(isMasked(masks, 50, 50)).toBe(false);
	});

	test("fixed and absolutely positioned overlays escape overflow outside their containing block", () => {
		environment();
		const frame = { x: 0, y: 0, width: 100, height: 100 };
		const containingBlock = box({ x: 0, y: 0, width: 200, height: 200 });
		const scrollingParent = box({ x: 20, y: 20, width: 60, height: 60 }, {
			parent: containingBlock, overflowX: "hidden", overflowY: "hidden",
		});
		const child = box(frame, { parent: scrollingParent });
		Object.assign(child.style, { position: "fixed" });
		expect(overlayClipMasks(child, frame, [])).toEqual([]);
		Object.assign(child.style, { position: "absolute" });
		Object.assign(child, { offsetParent: containingBlock });
		expect(overlayClipMasks(child, frame, [])).toEqual([]);
		Object.assign(child.style, { position: "fixed" });
		Object.assign(scrollingParent.style, { transform: "matrix(1,0,0,1,0,0)" });
		const masks = overlayClipMasks(child, frame, []);
		expect(isMasked(masks, 10, 50)).toBe(true);
		expect(isMasked(masks, 50, 50)).toBe(false);
	});

	test("boxless and ordinary inline ancestors do not create artificial zero-size clips", () => {
		environment();
		const frame = { x: 0, y: 0, width: 100, height: 100 };
		const parent = box({ x: 0, y: 0, width: 0, height: 0 }, { overflowX: "hidden", overflowY: "hidden" });
		const child = box(frame, { parent });
		for (const display of ["contents", "inline"]) {
			Object.assign(parent.style, { display });
			expect(overlayClipMasks(child, frame, [])).toEqual([]);
		}
	});

	test("slotted overlays inherit clipping from their rendered shadow ancestors", () => {
		environment();
		const frame = { x: 0, y: 0, width: 100, height: 100 };
		const host = box(frame);
		const clipper = box({ x: 10, y: 20, width: 50, height: 40 }, { overflowX: "hidden", overflowY: "hidden" });
		Object.assign(clipper, { getRootNode: () => ({ host }) });
		const slot = box(frame, { parent: clipper });
		Object.assign(slot.style, { display: "contents" });
		const child = box(frame, { parent: host });
		Object.assign(child, { assignedSlot: slot });
		const masks = overlayClipMasks(child, frame, []);
		expect(isMasked(masks, 20, 30)).toBe(false);
		expect(isMasked(masks, 70, 30)).toBe(true);
		expect(isMasked(masks, 20, 70)).toBe(true);
	});
});

test("fractional scroll fully covers the client and restores rounded holes", () => {
	environment();
	const frame = { x: 10.5, y: 20.25, width: 100.75, height: 60.625 };
	const parent = box({ ...frame }, { overflowY: "auto" });
	const element = box(frame, { parent });
	Object.assign(element, { ownerDocument: { documentElement: { clientWidth: 800, clientHeight: 600 },
		querySelectorAll: () => [box({ ...frame, width: 80, height: 40 })] } });
	const selectors = new Set([".pill"]);
	const masks = selectorMasks(element, selectors, new Map([[".pill", 999]]));
	expect(masks).toEqual([{ x: 0, y: 0, width: 80, height: 40, radius: 20 }]);
	expect(selectorMasks(element, selectors, new Map())[0]?.radius).toBeUndefined();
	expect(overlayClipMasks(element, { ...frame, y: -50 }, masks)).toEqual([
		{ x: 0, y: 0, width: frame.width, height: frame.height, fullCover: true },
	]);
	expect(overlayClipMasks(element, { ...frame, y: 5 }, masks)[0]).toEqual(masks[0]);
	expect(overlayClipMasks(element, frame, masks)).toEqual(masks);
});
