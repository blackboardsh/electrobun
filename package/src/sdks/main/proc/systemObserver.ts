// Share one native callback between JS consumers. Queue only copied scalar
// data and never deliver work to a listener removed before its turn.
export function createSystemObserver<Args extends number[], Value>(
	setHandler: (handler: ((...args: Args) => void) | null) => number | undefined,
	decode: (...args: Args) => Value | null,
	onReattach?: () => void,
) {
	type Listener = (value: Value) => void;
	const listeners = new Set<Listener>();
	let attached = false;
	let previouslyAttached = false;
	let closed = false;

	function changed(...args: Args) {
		if (!listeners.size) return;
		const recipients = [...listeners];
		queueMicrotask(() => {
			if (!recipients.some(entry => listeners.has(entry))) return;
			const next = decode(...args);
			if (next === null) return;
			for (const entry of recipients) {
				if (listeners.has(entry)) entry(next);
			}
		});
	}

	function subscribe(listener: Listener): (() => void) | null {
		if (closed) return null;
		if (typeof listener !== "function") throw new TypeError("Expected a system event listener");
		if (!listeners.size) {
			if (setHandler(changed) !== 0) return null;
			attached = true;
			if (previouslyAttached) onReattach?.();
			previouslyAttached = true;
		}
		const entry: Listener = value => listener(value);
		listeners.add(entry);
		return () => {
			if (listeners.delete(entry) && !listeners.size) detach();
		};
	}

	function detach() {
		// A failed native detach leaves the observer installed. Suppress JS
		// dispatch immediately and retry at shutdown.
		if (attached && setHandler(null) === 0) attached = false;
	}

	function stop() {
		closed = true;
		listeners.clear();
		detach();
	}

	return { subscribe, stop, get closed() { return closed; } };
}
