import { expect } from "bun:test";
import { OverlaySyncController, type Rect } from "../overlaySync";

// Shared by the native platform contract suites and preload behavior tests.
// Exercise the public callback rather than tying the contract to how sync()
// names variables or serializes its masks.
export function expectOverlayDipContract(platform: string) {
	const originalWindow = Object.getOwnPropertyDescriptor(globalThis, "window");
	try {
		for (const devicePixelRatio of [1, 1.25, 1.5, 2]) {
			Object.defineProperty(globalThis, "window", {
				configurable: true,
				value: { __electrobunPlatform: platform, devicePixelRatio, innerWidth: 1200, innerHeight: 900 },
			});
			const mask: Rect = { x: 35.5, y: 15.25, width: 10.5, height: 9.75 };
			for (const clipped of [false, true]) {
				const frame: Rect = { x: clipped ? -20.25 : 100.25, y: 40.5, width: 800.5, height: 600.25 };
				const synchronized: Array<{ frame: Rect; masks: Rect[] }> = [];
				const element = { getBoundingClientRect: () => frame } as HTMLElement;
				const controller = new OverlaySyncController(element, {
					getMasks: () => [mask],
					onSync: (value, json) => synchronized.push({ frame: value, masks: JSON.parse(json) }),
				});
				controller.forceSync();
				const expectedMasks = clipped
					? [mask, { x: 0, y: 0, width: 20.25, height: 600.25 }]
					: [mask];
				expect(synchronized).toEqual([{ frame, masks: expectedMasks }]);
			}
		}
	} finally {
		if (originalWindow) Object.defineProperty(globalThis, "window", originalWindow);
		else Reflect.deleteProperty(globalThis, "window");
	}
}
