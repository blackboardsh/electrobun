import type { MaskRect, Rect } from "./overlaySync";

export function selectorMasks(element: HTMLElement, selectors: Set<string>, radii: Map<string, number>): MaskRect[] {
	const frame = element.getBoundingClientRect();
	const masks: MaskRect[] = [];
	selectors.forEach(selector => {
		let matches: NodeListOf<Element>;
		try {
			matches = (element.ownerDocument ?? document).querySelectorAll(selector);
		} catch {
			return; // Ignore invalid selectors.
		}
		const requested = radii.get(selector) ?? 0;
		matches.forEach(match => {
			const { x, y, width, height } = match.getBoundingClientRect();
			const mask: MaskRect = { x: x - frame.x, y: y - frame.y, width, height };
			if (Number.isFinite(requested) && requested > 0) mask.radius = Math.min(requested, width / 2, height / 2);
			masks.push(mask);
		});
	});
	return masks;
}

// Native child views are siblings of the host browser, not DOM descendants.
// Translate rectangular CSS clipping into the existing view-local hole masks
// without shrinking the view itself (which would reflow its document).
export function overlayParent(element: Element): Element | null {
	const slot = (element as HTMLElement).assignedSlot;
	if (slot) return slot;
	if (element.parentElement) return element.parentElement;
	const root = element.getRootNode?.();
	return root && "host" in root ? (root as ShadowRoot).host : null;
}

function intersection(a: Rect, b: Rect): Rect {
	const x = Math.max(a.x, b.x);
	const y = Math.max(a.y, b.y);
	return { x, y, width: Math.max(0, Math.min(a.x + a.width, b.x + b.width) - x),
		height: Math.max(0, Math.min(a.y + a.height, b.y + b.height) - y) };
}

function positionedContainingBlock(element: Element, style: CSSStyleDeclaration): Element | null | undefined {
	if (style.position === "absolute") return (element as HTMLElement).offsetParent;
	if (style.position !== "fixed") return undefined;
	for (let parent = overlayParent(element); parent; parent = overlayParent(parent)) {
		const parentStyle = window.getComputedStyle(parent);
		if ((parentStyle.transform && parentStyle.transform !== "none") ||
			(parentStyle.perspective && parentStyle.perspective !== "none") ||
			(parentStyle.filter && parentStyle.filter !== "none") ||
			/(^|\s)(paint|layout|strict|content)(\s|$)/.test(parentStyle.contain) ||
			/(^|[,\s])(transform|perspective|filter)([,\s]|$)/.test(parentStyle.willChange)) return parent;
	}
	return null;
}

export function overlayClipMasks(element: HTMLElement, frame: Rect, masks: MaskRect[]): MaskRect[] {
	const bounds: Rect = { x: 0, y: 0, width: frame.width, height: frame.height };
	let visible = bounds;
	const clip = (rect: Rect) => { visible = intersection(visible, rect); };
	if (Number.isFinite(window.innerWidth) && Number.isFinite(window.innerHeight)) {
		clip({ x: -frame.x, y: -frame.y,
			width: element.ownerDocument?.documentElement.clientWidth ?? window.innerWidth,
			height: element.ownerDocument?.documentElement.clientHeight ?? window.innerHeight });
	}
	if (typeof window.getComputedStyle === "function") {
		let containingBlock = positionedContainingBlock(element, window.getComputedStyle(element));
		for (let parent = overlayParent(element); parent; parent = overlayParent(parent)) {
			// Out-of-flow descendants escape overflow ancestors between them and
			// their containing block. In particular, viewport-fixed overlays must
			// not be cut to an ordinary scrolling parent.
			if (containingBlock === null) break;
			if (containingBlock && parent !== containingBlock) continue;
			containingBlock = undefined;
			const style = window.getComputedStyle(parent);
			// These elements do not establish an overflow clipping box.
			if (style.display === "contents" || style.display === "inline") continue;
			const paintContainment = /(^|\s)(paint|strict|content)(\s|$)/.test(style.contain);
			const document = element.ownerDocument;
			const rootStyle = parent === document?.body ? window.getComputedStyle(document.documentElement) : undefined;
			const viewportOverflow = parent === document?.documentElement ||
				(parent === document?.body && rootStyle?.overflowX === "visible" && rootStyle?.overflowY === "visible");
			const clipsX = paintContainment || (!viewportOverflow && /^(hidden|clip|auto|scroll)$/.test(style.overflowX));
			const clipsY = paintContainment || (!viewportOverflow && /^(hidden|clip|auto|scroll)$/.test(style.overflowY));
			containingBlock = positionedContainingBlock(parent, style);
			if (!clipsX && !clipsY) continue;
			const rect = parent.getBoundingClientRect();
			const htmlParent = parent as HTMLElement;
			// client metrics exclude borders and scrollbars. Account for an
			// axis-aligned CSS scale; coordinates sent to native remain DIPs.
			const scaleX = htmlParent.offsetWidth > 0 ? rect.width / htmlParent.offsetWidth : 1;
			const scaleY = htmlParent.offsetHeight > 0 ? rect.height / htmlParent.offsetHeight : 1;
			clip({
				x: clipsX ? rect.x + parent.clientLeft * scaleX - frame.x : visible.x,
				y: clipsY ? rect.y + parent.clientTop * scaleY - frame.y : visible.y,
				width: clipsX ? parent.clientWidth * scaleX : visible.width,
				height: clipsY ? parent.clientHeight * scaleY : visible.height,
			});
		}
	}
	if (visible.width <= 0 || visible.height <= 0) return [{ ...bounds, fullCover: true }];
	if (visible.x === 0 && visible.y === 0 && visible.width === bounds.width && visible.height === bounds.height) {
		return masks;
	}
	// Keep these four strips disjoint. Intersect custom hole masks with the
	// surviving area so overlapping clipping ancestors cannot unmask pixels
	// in native even-odd paths or inflate their overlap bookkeeping.
	// Preserve a rounded hole's original corners when a clip strip crosses it.
	// Native regions subtract the union of all holes.
	const clippedMasks = masks.map(mask => mask.radius ? mask : intersection(mask, visible))
		.filter(mask => mask.width > 0 && mask.height > 0);
	const right = visible.x + visible.width;
	const bottom = visible.y + visible.height;
	if (visible.y > 0) clippedMasks.push({ x: 0, y: 0, width: bounds.width, height: visible.y });
	if (bottom < bounds.height) clippedMasks.push({ x: 0, y: bottom, width: bounds.width, height: bounds.height - bottom });
	if (visible.x > 0) clippedMasks.push({ x: 0, y: visible.y, width: visible.x, height: visible.height });
	if (right < bounds.width) clippedMasks.push({ x: right, y: visible.y, width: bounds.width - right, height: visible.height });
	return clippedMasks;
}
