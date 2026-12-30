export type PointerMotion = Readonly<{ movementX: number; movementY: number }>;

type Read = (id: number, operation: 0 | 1 | 2, delta: Float64Array) => boolean;

// A single physical pointer has a single owner. Native event handlers
// release independently of JS and accumulate movement until the next read.
export function createPointerLock(read: Read) {
	const delta = new Float64Array(2);
	let owner: { id: number; timer: ReturnType<typeof setInterval> } | undefined;

	function stop(id = owner?.id) {
		if (!owner || owner.id !== id) return;
		const active = owner;
		owner = undefined;
		clearInterval(active.timer);
		read(active.id, 0, delta);
	}

	function lock(id: number, move: (event: PointerMotion) => void): boolean {
		if (owner || typeof move !== "function" || !read(id, 1, delta)) return false;
		const timer = setInterval(() => {
			if (owner?.timer !== timer) return;
			if (!read(id, 2, delta)) return stop(id);
			const [movementX, movementY] = delta;
			if (!movementX && !movementY) return;
			try { move({ movementX: movementX!, movementY: movementY! }); }
			catch (error) {
				stop(id);
				console.error("Pointer motion handler failed", error);
			}
		}, 8);
		owner = { id, timer };
		return true;
	}

	return { lock, stop };
}
