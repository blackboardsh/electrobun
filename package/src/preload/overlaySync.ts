import "./globals.d.ts";
import { overlayClipMasks, overlayParent } from "./overlayClip";

export interface Rect {
	x: number;
	y: number;
	width: number;
	height: number;
}

export type MaskRect = Rect;

export type OverlaySyncOptions = {
	onSync: (rect: Rect, masksJson: string) => void;
	getMasks?: () => MaskRect[];
	burstIntervalMs?: number;
	baseIntervalMs?: number;
	burstDurationMs?: number;
};

export class OverlaySyncController {
	private element: HTMLElement;
	private options: Required<OverlaySyncOptions>;
	private lastRect: Rect = { x: 0, y: 0, width: 0, height: 0 };
	private lastMasksJson = "[]";
	private resizeObserver: ResizeObserver | null = null;
	private intersectionObserver: IntersectionObserver | null = null;
	private mutationObserver: MutationObserver | null = null;
	private layoutAncestors: Element[] = [];
	private positionLoop: ReturnType<typeof setTimeout> | null = null;
	private activityHandler: (() => void) | null = null;
	private burstUntil = 0;
	private running = false;

	constructor(element: HTMLElement, options: OverlaySyncOptions) {
		this.element = element;
		this.options = {
			onSync: options.onSync,
			getMasks: options.getMasks ?? (() => []),
			burstIntervalMs: options.burstIntervalMs ?? 50,
			baseIntervalMs: options.baseIntervalMs ?? 1000,
			burstDurationMs: options.burstDurationMs ?? 500,
		};
	}

	start() {
		if (this.running) return;
		this.running = true;
		this.resizeObserver = new ResizeObserver(() => {
			if (!this.running) return;
			this.sync();
			this.scheduleNext();
		});
		if (typeof IntersectionObserver !== "undefined") {
			this.intersectionObserver = new IntersectionObserver(() => {
				if (this.running) this.forceSync();
			});
			this.intersectionObserver.observe(this.element);
		}
		if (typeof MutationObserver !== "undefined") {
			this.mutationObserver = new MutationObserver(() => {
				if (!this.running) return;
				this.observeLayoutAncestors();
				this.forceSync();
			});
		}
		this.observeLayoutAncestors();
		this.activityHandler = () => this.forceSync();
		window.addEventListener("resize", this.activityHandler);
		// Scroll does not bubble. Capture also observes nested scrolling panels.
		window.addEventListener("scroll", this.activityHandler, true);
		window.addEventListener("transitionrun", this.activityHandler, true);
		window.addEventListener("animationstart", this.activityHandler, true);
		this.scheduleNext();
	}

	stop() {
		this.running = false;
		if (this.resizeObserver) this.resizeObserver.disconnect();
		if (this.intersectionObserver) this.intersectionObserver.disconnect();
		if (this.mutationObserver) this.mutationObserver.disconnect();
		if (this.positionLoop !== null) clearTimeout(this.positionLoop);
		if (this.activityHandler) {
			window.removeEventListener("resize", this.activityHandler);
			window.removeEventListener("scroll", this.activityHandler, true);
			window.removeEventListener("transitionrun", this.activityHandler, true);
			window.removeEventListener("animationstart", this.activityHandler, true);
		}
		this.resizeObserver = null;
		this.intersectionObserver = null;
		this.mutationObserver = null;
		this.layoutAncestors = [];
		this.positionLoop = null;
		this.activityHandler = null;
	}

	forceSync() {
		this.sync(true);
		this.scheduleNext();
	}

	private observeLayoutAncestors() {
		const ancestors: Element[] = [];
		for (let current: Element | null = this.element; current; current = overlayParent(current)) {
			ancestors.push(current);
		}
		if (ancestors.length === this.layoutAncestors.length &&
			ancestors.every((ancestor, i) => ancestor === this.layoutAncestors[i])) return;
		this.mutationObserver?.disconnect();
		this.resizeObserver?.disconnect();
		this.layoutAncestors = ancestors;
		for (const ancestor of ancestors) {
			this.resizeObserver?.observe(ancestor);
			// Watch layout-related ancestor changes and reparenting, without
			// observing all text/subtree mutations in a streaming host page.
			this.mutationObserver?.observe(ancestor, {
				attributes: true,
				attributeFilter: ["class", "style", "hidden", "slot", "name"],
				childList: true,
			});
		}
	}

	private scheduleNext() {
		if (!this.running) return;
		if (this.positionLoop !== null) clearTimeout(this.positionLoop);
		const interval = performance.now() < this.burstUntil
			? this.options.burstIntervalMs : this.options.baseIntervalMs;
		this.positionLoop = setTimeout(() => {
			this.positionLoop = null;
			this.sync();
			this.scheduleNext();
		}, interval);
	}

	setLastRect(rect: Rect) {
		this.lastRect = rect;
	}

	private sync(force = false) {
		const rect = this.element.getBoundingClientRect();
		const newRect: Rect = {
			x: rect.x,
			y: rect.y,
			width: rect.width,
			height: rect.height,
		};

		if (newRect.width === 0 && newRect.height === 0) {
			return;
		}
		const masksJson = JSON.stringify(overlayClipMasks(this.element, newRect, this.options.getMasks()));

		if (
			!force &&
			newRect.x === this.lastRect.x &&
			newRect.y === this.lastRect.y &&
			newRect.width === this.lastRect.width &&
			newRect.height === this.lastRect.height &&
			masksJson === this.lastMasksJson
		) {
			return;
		}

		this.burstUntil = performance.now() + this.options.burstDurationMs;
		this.lastRect = newRect;
		this.lastMasksJson = masksJson;

		// DOM CSS pixels are Electrobun DIPs. Native wrappers own the single
		// DIP-to-physical-pixel conversion at the platform boundary.
		this.options.onSync(newRect, masksJson);
	}
}
