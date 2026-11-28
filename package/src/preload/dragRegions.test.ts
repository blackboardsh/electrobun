import { describe, expect, test } from "bun:test";
import {
	DRAG_REGION_COMPATIBILITY_CSS,
	isAppRegionDragTarget,
	registerDragRegionListeners,
	rewriteAppRegionDeclarations,
} from "./dragRegions";

class TestElement {
	parentElement: TestElement | null;
	readonly classList: { contains: (name: string) => boolean };
	readonly computed: Record<string, string>;
	private readonly inlineStyle: string | null;

	constructor(options: {
		parent?: TestElement;
		classes?: string[];
		computed?: Record<string, string>;
		style?: string;
	} = {}) {
		this.parentElement = options.parent ?? null;
		const classes = new Set(options.classes ?? []);
		this.classList = { contains: (name) => classes.has(name) };
		this.computed = options.computed ?? {};
		this.inlineStyle = options.style ?? null;
	}

	getAttribute(name: string): string | null {
		return name === "style" ? this.inlineStyle : null;
	}
}

const readComputedStyle = (element: Element) => ({
	getPropertyValue: (propertyName: string) =>
		(element as unknown as TestElement).computed[propertyName] ?? "",
});

function asEventTarget(element: TestElement): EventTarget {
	return element as unknown as EventTarget;
}

describe("drag-region stylesheet mirroring", () => {
	test("maps legacy drag classes onto native app-region CSS", () => {
		expect(DRAG_REGION_COMPATIBILITY_CSS).toContain(
			".electrobun-webkit-app-region-drag",
		);
		expect(DRAG_REGION_COMPATIBILITY_CSS).toContain(
			"-webkit-app-region: drag",
		);
		expect(DRAG_REGION_COMPATIBILITY_CSS).toContain(
			"-webkit-app-region: no-drag",
		);
	});

	test("rewrites stylesheet declarations without touching comments, strings, or selectors", () => {
		const source = `
/* .ignored { -webkit-app-region: drag; } */
[data-value="app-region: drag"] { content: "-webkit-app-region: drag"; }
@media (min-width: 1px) {
  .drag-overlay { background: rgba(255, 255, 255, 0); -webkit-app-region: drag !important; }
  .controls { app-region: no-drag; }
}`;
		const rewritten = rewriteAppRegionDeclarations(source);

		expect(rewritten).toContain("/* .ignored { -webkit-app-region: drag; } */");
		expect(rewritten).toContain('content: "-webkit-app-region: drag"');
		expect(rewritten).toContain("--electrobun-app-region: drag !important");
		expect(rewritten).toContain("--electrobun-app-region: no-drag");
		expect(rewritten).toContain("background: rgba(255, 255, 255, 0)");
	});
});

describe("drag-region DOM targeting", () => {
	test("recognizes a stylesheet-declared transparent drag region", () => {
		const target = new TestElement({
			computed: { "--electrobun-app-region": "drag" },
		});

		expect(isAppRegionDragTarget(asEventTarget(target), readComputedStyle)).toBe(
			true,
		);
	});

	test("a stylesheet no-drag descendant overrides a drag ancestor", () => {
		const dragParent = new TestElement({
			computed: { "--electrobun-app-region": "drag" },
		});
		const noDragChild = new TestElement({
			parent: dragParent,
			computed: { "--electrobun-app-region": "no-drag" },
		});

		expect(
			isAppRegionDragTarget(asEventTarget(noDragChild), readComputedStyle),
		).toBe(false);
	});

	test("retains class and inline-style behavior", () => {
		const classTarget = new TestElement({
			classes: ["electrobun-webkit-app-region-drag"],
		});
		const inlineTarget = new TestElement({
			computed: { "--electrobun-app-region": "no-drag" },
			style: "color: red; -webkit-app-region: drag",
		});
		const excludedChild = new TestElement({
			parent: classTarget,
			classes: ["electrobun-webkit-app-region-no-drag"],
		});

		expect(
			isAppRegionDragTarget(asEventTarget(classTarget), readComputedStyle),
		).toBe(true);
		expect(
			isAppRegionDragTarget(asEventTarget(inlineTarget), readComputedStyle),
		).toBe(true);
		expect(
			isAppRegionDragTarget(asEventTarget(excludedChild), readComputedStyle),
		).toBe(false);
	});

	test("preload listeners send move messages only for drag targets", () => {
		const listeners = new Map<string, (event: { target: EventTarget; button: number }) => void>();
		const targetDocument = {
			addEventListener(
				type: string,
				listener: (event: { target: EventTarget; button: number }) => void,
			) {
				listeners.set(type, listener);
			},
		} as unknown as Document;
		const messages: Array<{ type: string; payload: unknown }> = [];
		const dragTarget = new TestElement({
			computed: { "--electrobun-app-region": "drag" },
		});
		const noDragTarget = new TestElement();

		registerDragRegionListeners(
			targetDocument,
			() => 42,
			(type, payload) => messages.push({ type, payload }),
			readComputedStyle,
		);
		listeners.get("mousedown")?.({ target: asEventTarget(dragTarget), button: 2 });
		listeners.get("mouseup")?.({ target: asEventTarget(dragTarget), button: 2 });
		listeners.get("mousedown")?.({ target: asEventTarget(dragTarget), button: 0 });
		// A drag can end over an unrelated control or outside the drag region.
		listeners.get("mouseup")?.({ target: asEventTarget(noDragTarget), button: 0 });
		listeners.get("mouseup")?.({ target: asEventTarget(dragTarget), button: 0 });
		listeners.get("mousedown")?.({ target: asEventTarget(noDragTarget), button: 0 });

		expect(messages).toEqual([
			{ type: "startWindowMove", payload: { id: 42 } },
			{ type: "stopWindowMove", payload: { id: 42 } },
		]);
	});

	test("drag requests identify the mouse-down and clear capture after missed releases", () => {
		type Input = { target: EventTarget; button: number; timeStamp: number; detail: number };
		const listeners = new Map<string, (event: Input) => void>();
		let blur = () => {};
		const timeOrigin = 1_790_000_000_000;
		const targetDocument = {
			defaultView: {
				performance: { timeOrigin },
				addEventListener(type: string, listener: () => void) {
					if (type === "blur") blur = listener;
				},
			},
			addEventListener(type: string, listener: (event: Input) => void) {
				listeners.set(type, listener);
			},
		} as unknown as Document;
		const messages: Array<{ type: string; payload: unknown }> = [];
		const drag = asEventTarget(new TestElement({ computed: { "--electrobun-app-region": "drag" } }));
		const control = asEventTarget(new TestElement());
		registerDragRegionListeners(targetDocument, () => 17,
			(type, payload) => messages.push({ type, payload }), readComputedStyle);
		const down = (target: EventTarget, timeStamp = 25.5, detail = 2) => {
			listeners.get("mousedown")?.({ target, button: 0, timeStamp, detail });
		};
		const up = () => listeners.get("mouseup")?.({ target: control, button: 0, timeStamp: 30, detail: 2 });

		down(drag);
		expect(messages[0]).toEqual({
			type: "startWindowMove", payload: { id: 17, mouseDownTimestamp: timeOrigin + 25.5, clickCount: 2 },
		});
		// Native dragging may consume release. A later ordinary control click
		// must not send a stale stop for a different gesture.
		down(control);
		up();
		expect(messages).toHaveLength(1);
		down(drag, 100, 1);
		blur();
		up();
		expect(messages).toHaveLength(3);
		expect(messages[2]).toEqual({ type: "stopWindowMove", payload: { id: 17 } });

		for (const [timeStamp, detail] of [[NaN, 1], [Infinity, 1], [-1, 1], [10, 0], [10, 1.5], [10, 2 ** 32]]) {
			down(drag, timeStamp, detail);
			expect(messages.at(-1)).toEqual({ type: "startWindowMove", payload: { id: 17 } });
		}
	});
});
