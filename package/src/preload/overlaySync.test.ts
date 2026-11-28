import { describe, expect, test } from "bun:test";
import { OverlaySyncController, type Rect } from "./overlaySync";

describe("native overlay coordinate contract", () => {
	test("forwards CSS-pixel frames and masks as DIPs at fractional and 2x DPR", () => {
		const cssRect: Rect = { x: 100.25, y: 40.5, width: 800.5, height: 600.25 };
		const cssMasks: Rect[] = [
			{ x: 10.5, y: 20.25, width: 100.75, height: 50.5 },
		];
		const originalWindow = Object.getOwnPropertyDescriptor(globalThis, "window");

		try {
			for (const devicePixelRatio of [1.5, 2]) {
				Object.defineProperty(globalThis, "window", {
					configurable: true,
					value: {
						__electrobunPlatform: "windows",
						devicePixelRatio,
					},
				});

				const synchronized: Array<{ frame: Rect; masks: Rect[] }> = [];
				const element = {
					getBoundingClientRect: () => cssRect,
				} as HTMLElement;
				const controller = new OverlaySyncController(element, {
					getMasks: () => cssMasks,
					onSync: (frame, masksJson) => {
						synchronized.push({
							frame,
							masks: JSON.parse(masksJson) as Rect[],
						});
					},
				});

				controller.forceSync();

				expect(synchronized).toEqual([
					{ frame: cssRect, masks: cssMasks },
				]);
			}
		} finally {
			if (originalWindow) {
				Object.defineProperty(globalThis, "window", originalWindow);
			} else {
				Reflect.deleteProperty(globalThis, "window");
			}
		}
	});
});

test("overlay observers trigger bursts while idle polling and lifecycle remain bounded", () => {
  const globals = ["window", "performance", "ResizeObserver", "IntersectionObserver", "MutationObserver", "setTimeout", "clearTimeout"] as const;
  const originals = new Map(globals.map((name) => [name, Object.getOwnPropertyDescriptor(globalThis, name)]));
  let now = 0;
  let nextTimer = 0;
  let reads = 0;
  let disconnects = 0;
  const timers = new Map<number, { at: number; callback: () => void }>();
  const listeners = new Map<string, () => void>();
  const observerCallbacks: Array<() => void> = [];
  const mutationCallbacks: Array<() => void> = [];
  const mutationTargets = new Map<Element, MutationObserverInit>();
  let mutationDisconnects = 0;
  const observed: HTMLElement[] = [];
  const set = (name: string, value: unknown) => Object.defineProperty(globalThis, name, { configurable: true, value });
  const advance = (until: number) => {
    for (;;) {
      const next = [...timers].sort((a, b) => a[1].at - b[1].at)[0];
      if (!next || next[1].at > until) break;
      now = next[1].at;
      timers.delete(next[0]);
      next[1].callback();
    }
    now = until;
  };
  class Observer {
    constructor(callback: () => void) { observerCallbacks.push(callback); }
    observe(element: HTMLElement) { observed.push(element); }
    disconnect() { disconnects++; }
  }
  try {
    set("performance", { now: () => now });
    set("setTimeout", (callback: () => void, delay: number) => {
      const id = ++nextTimer;
      timers.set(id, { at: now + delay, callback });
      return id;
    });
    set("clearTimeout", (id: number) => timers.delete(id));
    set("ResizeObserver", Observer);
    set("IntersectionObserver", Observer);
    set("MutationObserver", class {
      constructor(callback: () => void) { mutationCallbacks.push(callback); }
      observe(element: Element, options: MutationObserverInit) { mutationTargets.set(element, options); }
      disconnect() { mutationTargets.clear(); mutationDisconnects++; }
    });
    set("window", {
      addEventListener(name: string, handler: () => void, capture = false) { listeners.set(`${name}:${capture}`, handler); },
      removeEventListener(name: string, _handler: () => void, capture = false) { listeners.delete(`${name}:${capture}`); },
    });
    let rect: Rect = { x: 1, y: 2, width: 30, height: 40 };
    const frames: Rect[] = [];
    const firstParent = { parentElement: null } as unknown as Element;
    const elementNode = { parentElement: firstParent, getBoundingClientRect: () => { reads++; return rect; } };
    const element = elementNode as unknown as HTMLElement;
    const controller = new OverlaySyncController(element, { onSync: frame => frames.push(frame) });
    controller.setLastRect(rect);
    controller.start();
    controller.start();
    expect(observed).toHaveLength(3);
    expect(mutationTargets.size).toBe(2);
    expect(mutationTargets.get(firstParent)).toEqual({
      attributes: true, attributeFilter: ["class", "style", "hidden", "slot", "name"], childList: true,
    });
    expect(timers.size).toBe(1);
    advance(999);
    expect(reads).toBe(0);
    advance(1000);
    expect(reads).toBe(1);
    rect = { ...rect, x: 50 };
    listeners.get("scroll:true")!();
    expect(frames.at(-1)).toEqual(rect);
    expect(timers.size).toBe(1);
    advance(1049);
    expect(reads).toBe(2);
    advance(1050);
    expect(reads).toBe(3);
    advance(1500);
    const afterBurst = reads;
    advance(2499);
    expect(reads).toBe(afterBurst);
    advance(2500);
    expect(reads).toBe(afterBurst + 1);
    rect = { ...rect, width: 60 };
    observerCallbacks[0]!();
    expect(frames.at(-1)).toEqual(rect);
    observerCallbacks[1]!();
    expect(timers.size).toBe(1);
    // An ancestor class/style change can move the overlay without resizing it
    // or crossing an intersection threshold. Reparenting rebinds that scope.
    rect = { ...rect, y: 80 };
    mutationCallbacks[0]!();
    expect(frames.at(-1)).toEqual(rect);
    const secondParent = { parentElement: null } as unknown as Element;
    elementNode.parentElement = secondParent;
    mutationCallbacks[0]!();
    expect(mutationTargets.has(firstParent)).toBe(false);
    expect(mutationTargets.has(secondParent)).toBe(true);
    expect(mutationTargets.size).toBe(2);
    // A transform animation keeps the 50 ms cadence beyond the initial 500 ms
    // burst, then returns to the slow fallback when its geometry settles.
    listeners.get("animationstart:true")!();
    const animationStart = now;
    for (let frame = 1; frame <= 12; frame++) {
      rect = { ...rect, x: rect.x + 1 };
      advance(animationStart + frame * 50);
      expect(frames.at(-1)).toEqual(rect);
      expect(timers.size).toBe(1);
    }
    const animationEnd = now;
    advance(animationEnd + 500);
    const settledReads = reads;
    advance(animationEnd + 1499);
    expect(reads).toBe(settledReads);
    controller.stop();
    expect(timers.size).toBe(0);
    expect(listeners.size).toBe(0);
    expect(disconnects).toBe(4);
    expect(mutationTargets.size).toBe(0);
    expect(mutationDisconnects).toBe(3);
    const stoppedReads = reads;
    observerCallbacks.forEach(callback => callback());
    mutationCallbacks.forEach(callback => callback());
    advance(5000);
    expect(reads).toBe(stoppedReads);
  } finally {
    for (const name of globals) {
      const original = originals.get(name);
      if (original) Object.defineProperty(globalThis, name, original);
      else Reflect.deleteProperty(globalThis, name);
    }
  }
});
