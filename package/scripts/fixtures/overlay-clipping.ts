import { OverlaySyncController, type Rect } from "../../src/preload/overlaySync";

const element = document.getElementById("overlay") as HTMLElement;
const scroller = document.getElementById("scroller") as HTMLElement;
let customMasks: Rect[] = [];
let latest = { version: 0, frame: { x: 0, y: 0, width: 0, height: 0 }, masks: [] as Rect[] };
let controller = new OverlaySyncController(element, {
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
	slotted: () => {
		controller.stop();
		const host = document.createElement("div");
		host.style.cssText = "position:absolute;left:280px;top:20px";
		host.attachShadow({ mode: "open" }).innerHTML = '<div style="width:80px;height:60px;overflow:hidden"><slot></slot></div>';
		const child = document.createElement("div");
		child.style.cssText = "width:140px;height:80px";
		host.append(child);
		document.body.append(host);
		controller = new OverlaySyncController(child, {
			onSync: (frame, json) => { latest = { version: latest.version + 1, frame, masks: JSON.parse(json) }; },
		});
		controller.start();
		controller.forceSync();
	},
	stop: () => controller.stop(),
} });
