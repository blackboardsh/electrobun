import { describe, expect, test } from "bun:test";
import { OverlaySyncController, type Rect } from "./overlaySync";
import { expectOverlayDipContract } from "./__tests__/overlayDipContract";

describe("native overlay coordinate contract", () => {
	test("forwards fractional frames and clipping masks as DIPs at every device scale", () => {
		for (const platform of ["darwin", "linux", "windows"]) expectOverlayDipContract(platform);
	});
});

test("captured scroll sends only the overlays whose frame or masks changed", () => {
	const globals = ["window", "ResizeObserver", "IntersectionObserver", "MutationObserver"] as const;
	const originals = new Map(globals.map(name => [name, Object.getOwnPropertyDescriptor(globalThis, name)]));
	const host = Object.assign(new EventTarget(), { innerWidth: 800, innerHeight: 600, devicePixelRatio: 1 });
	const scroll = () => host.dispatchEvent(new Event("scroll"));
	const overlays: OverlaySyncController[] = [];
	const rects = Array.from({ length: 4 }, (_, i) => ({ x: i * 100 + 10.5, y: 10, width: 80.25, height: 40 }));
	const masks: Rect[][] = rects.map(() => []);
	const sends: { i: number; frame: Rect; masks: Rect[] }[] = [];
	const takeSends = () => sends.splice(0);
	try {
		for (const name of globals) Object.defineProperty(globalThis, name, { configurable: true, value: undefined });
		Object.defineProperty(globalThis, "window", { configurable: true, value: host });
		Object.defineProperty(globalThis, "ResizeObserver", { configurable: true, value: class {
			observe() {}
			disconnect() {}
		} });
		for (const [i, rect] of rects.entries()) {
			const element = { getBoundingClientRect: () => rect } as unknown as HTMLElement;
			const controller = new OverlaySyncController(element, {
				getMasks: () => masks[i]!,
				onSync: (frame, json) => sends.push({ i, frame, masks: JSON.parse(json) }),
			});
			overlays.push(controller);
			controller.start();
			controller.forceSync();
		}
		expect(takeSends()).toHaveLength(4);
		for (let i = 0; i < 120; i++) scroll();
		expect(takeSends()).toHaveLength(0);
		for (let i = 0; i < 120; i++) {
			rects[0]!.x += 0.25;
			scroll();
		}
		expect(takeSends().map(send => [send.i, send.frame.x])).toEqual(
			Array.from({ length: 120 }, (_, i) => [0, 10.75 + i * 0.25]),
		);
		// Viewport clipping changes without changing the overlay's own frame.
		host.innerWidth = 385.25;
		scroll();
		expect(takeSends()).toEqual([{ i: 3, frame: rects[3]!, masks: [{ x: 74.75, y: 0, width: 5.5, height: 40 }] }]);
		masks[1]!.push({ x: 2, y: 3, width: 4.5, height: 5 });
		scroll();
		expect(takeSends()).toEqual([{ i: 1, frame: rects[1]!, masks: masks[1]! }]);
		overlays[2]!.forceSync();
		expect(takeSends()).toEqual([{ i: 2, frame: rects[2]!, masks: [] }]);
		host.dispatchEvent(new Event("resize"));
		expect(takeSends()).toHaveLength(4);
		host.devicePixelRatio = 1.25;
		scroll();
		expect(takeSends().map(send => send.frame)).toEqual(rects);
		scroll();
		expect(takeSends()).toHaveLength(0);
	} finally {
		for (const controller of overlays) controller.stop();
		for (const name of globals) {
			const original = originals.get(name);
			if (original) Object.defineProperty(globalThis, name, original);
			else Reflect.deleteProperty(globalThis, name);
		}
	}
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
    const afterResize = frames.length;
    observerCallbacks[1]!();
    expect(frames).toHaveLength(afterResize);
    rect = { ...rect, x: 51.25 };
    observerCallbacks[1]!();
    expect(frames.at(-1)).toEqual(rect);
    expect(timers.size).toBe(1);
    // An ancestor class/style change can move the overlay without resizing it
    // or crossing an intersection threshold. Reparenting rebinds that scope.
    rect = { ...rect, y: 80 };
    mutationCallbacks[0]!();
    expect(frames.at(-1)).toEqual(rect);
    const secondParent = { parentElement: null } as unknown as Element;
    elementNode.parentElement = secondParent;
    const beforeReparent = frames.length;
    mutationCallbacks[0]!();
    expect(frames).toHaveLength(beforeReparent);
    expect(mutationTargets.has(firstParent)).toBe(false);
    expect(mutationTargets.has(secondParent)).toBe(true);
    expect(mutationTargets.size).toBe(2);
    // A transform animation keeps the 50 ms cadence beyond the initial 500 ms
    // burst, then returns to the slow fallback when its geometry settles.
    advance(now + 1500);
    const beforeAnimation = frames.length;
    listeners.get("animationstart:true")!();
    expect(frames).toHaveLength(beforeAnimation);
    const animationStart = now;
    for (let frame = 1; frame <= 12; frame++) {
      rect = { ...rect, x: rect.x + 1 };
      advance(animationStart + frame * 50);
      expect(frames.at(-1)).toEqual(rect);
      expect(timers.size).toBe(1);
    }
    const animationEnd = now;
    expect(frames).toHaveLength(beforeAnimation + 12);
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
