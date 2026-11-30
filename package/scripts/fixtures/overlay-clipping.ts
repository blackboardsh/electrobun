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
let pendingMutation: (() => void) | null = null;
function mutate(change: () => void) {
	// Capture the baseline in the same JavaScript invocation as the change.
	// An observer may have published another snapshot since the native read.
	const previousVersion = latest.version;
	change();
	return previousVersion;
}
Object.assign(window, { overlayFixture: {
	read: () => latest,
	scroll: (left: number) => mutate(() => { scroller.scrollLeft = left; }),
	resizeAncestor: (width: number) => mutate(() => { scroller.style.width = `${width}px`; }),
	// Hold the mutation so the regression can deterministically observe a
	// duplicate notification before it commits the change and its baseline.
	prepareScroll: (left: number) => {
		if (pendingMutation) throw new Error("Overlay mutation already pending");
		pendingMutation = () => { scroller.scrollLeft = left; };
		controller.forceSync();
	},
	commitMutation: () => {
		if (!pendingMutation) throw new Error("No overlay mutation pending");
		const change = pendingMutation;
		pendingMutation = null;
		return mutate(change);
	},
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
