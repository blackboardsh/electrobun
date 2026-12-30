// Native coordinates are fractions of the client area, independent of page zoom and DPI.
// Poll only for explicitly forwarding windows. Mouse movement alone misses window
// repositioning and button releases at the end of a drag.
export function forwardMouse(
	sample: (out: Float64Array) => boolean,
	send: (script: string) => void,
) {
	const point = new Float64Array(3);
	let inside = false;
	let x = 0, y = 0, pressed = 0;
	const poll = () => {
		const next = sample(point) && point[0]! >= 0 && point[0]! < 1 &&
			point[1]! >= 0 && point[1]! < 1;
		if (!next && !inside) return;
		if (next && inside && point[0] === x && point[1] === y && point[2] === pressed) return;
		inside = next;
		if (next) {
			x = point[0]!;
			y = point[1]!;
			pressed = point[2]!;
		}
		// Only synthetic hover events. Never dispatch clicks or button transitions.
		send(`(() => {
			const clientX = ${x} * innerWidth, clientY = ${y} * innerHeight;
			const key = Symbol.for("electrobun.forwardMouse.target");
			const before = window[key];
			const target = ${inside} && (document.elementFromPoint(clientX, clientY) || document);
			window[key] = target;
			if (before && before !== target) {
				before.dispatchEvent(new MouseEvent("mouseleave", {clientX, clientY, view: window}));
			}
			if (target) target.dispatchEvent(new MouseEvent("mousemove", {clientX, clientY, view: window, bubbles: true}));
			else window.dispatchEvent(new MouseEvent("mouseleave", {clientX, clientY, view: window}));
		})()`);
	};
	const timer = setInterval(poll, 32);
	timer.unref();
	return () => clearInterval(timer);
}
