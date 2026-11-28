import { OverlaySyncController, type Rect } from "../../src/preload/overlaySync";

const element = document.getElementById("overlay") as HTMLElement;
const scroller = document.getElementById("scroller") as HTMLElement;
let customMasks: Rect[] = [];
let latest = { version: 0, frame: { x: 0, y: 0, width: 0, height: 0 }, masks: [] as Rect[] };
const controller = new OverlaySyncController(element, {
	onSync: (frame, json) => { latest = { version: latest.version + 1, frame, masks: JSON.parse(json) }; },
	getMasks: () => customMasks,
});
controller.start();
controller.forceSync();
Object.assign(window, { overlayFixture: {
	read: () => latest,
	scroll: (left: number) => { scroller.scrollLeft = left; },
	resizeAncestor: (width: number) => { scroller.style.width = `${width}px`; },
	customMask: () => { customMasks = [{ x: 0, y: 0, width: 120, height: 40 }]; controller.forceSync(); },
	stop: () => controller.stop(),
} });
