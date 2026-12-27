import { createReadyWake } from "./readyWake";
import { ptr, type Pointer } from "bun:ffi";
import { isAbsolute } from "node:path";
import { statuses } from "./coreStatus";
import { createPathReader, failure, maxPath } from "./filePathResult";

export type FileDragAction = "copy" | "link";
export type FileDropStatus = typeof statuses[number];
export type FileDropEvent = { path: string; x: number; y: number; action: FileDragAction };
export type FileDragResult =
	| { status: "ok"; action: FileDragAction }
	| { status: Exclude<FileDropStatus, "ok"> };

interface FileDragApi {
	electrobunSetFileDrop(id: number, mask: number, wake: Pointer | null): number;
	electrobunReadFileDrop(id: number, bytes: Uint8Array, capacity: number, length: Uint32Array,
		x: Float64Array, y: Float64Array, action: Uint32Array): number;
	electrobunDragFilesWithWake(id: number, paths: Uint8Array, count: number, mask: number, wake: Pointer,
		token: BigUint64Array): number;
	electrobunReadDragFiles(id: number, token: bigint, action: Uint32Array): number;
	electrobunReleaseDragFiles(id: number, token: bigint): number;
}

function actionMask(actions: readonly FileDragAction[]) {
	if (!Array.isArray(actions)) return 0;
	let mask = 0;
	for (const action of actions) {
		if (action === "copy") mask |= 1;
		else if (action === "link") mask |= 2;
		else return 0;
	}
	return mask;
}

function accepted(value: number, mask: number) {
	if (!(value & mask)) return;
	if (value === 1) return "copy";
	if (value === 2) return "link";
	return;
}

// On supported 64-bit targets put the pointer table and all its NUL-terminated
// strings in one allocation. Passing it directly keeps every pointer alive.
function packPaths(paths: readonly string[]) {
	if (!Array.isArray(paths)) return;
	const count = paths.length;
	if (!count || count > 64) return;
	const encoder = new TextEncoder();
	const strings: Uint8Array[] = [];
	let total = 0;
	for (let i = 0; i < count; i++) {
		const path = paths[i];
		if (typeof path !== "string" || path.length > maxPath || !isAbsolute(path) ||
			/[\0\uD800-\uDFFF]/u.test(path)) return;
		const bytes = encoder.encode(path);
		total += bytes.length;
		if (bytes.length > maxPath || total > 1048576) return;
		strings.push(bytes);
	}
	const data = new Uint8Array(count * (BigUint64Array.BYTES_PER_ELEMENT + 1) + total);
	const table = new BigUint64Array(data.buffer, 0, count);
	const base = BigInt(ptr(data));
	let offset = table.byteLength;
	for (const [i, bytes] of strings.entries()) {
		table[i] = base + BigInt(offset);
		data.set(bytes, offset);
		offset += bytes.length + 1;
	}
	return { data, count };
}

type Callback = { ptr: Pointer | null };
type Drop = { handler: (event: FileDropEvent) => void; mask: number; queued: boolean };
type Drag = { id: number; mask: number; resolve: (result: FileDragResult) => void };

export function createFileDrag(
	symbols: () => FileDragApi | undefined,
	makeDropWake: (wake: (id: number) => void) => Callback,
	makeDragWake: (wake: () => void) => Callback,
) {
	const drops = new Map<number, Drop>();
	const drags = new Map<bigint, Drag>();
	// Both callbacks may be invoked inline or arrive after teardown. Keep them
	// alive for the whole runtime and perform all native reads on the next turn.
	let dropWake: Callback | undefined;
	let dragWake: Callback | undefined;
	const wake = createReadyWake(() => {
		for (const token of drags.keys()) finish(token);
	});

	function drain(id: number, drop: Drop) {
		drop.queued = false;
		const api = symbols();
		if (!api) return;
		const x = new Float64Array(1), y = new Float64Array(1), action = new Uint32Array(1);
		const read = createPathReader((bytes, length) =>
			api.electrobunReadFileDrop(id, bytes, bytes.length, length, x, y, action));
		while (drops.get(id) === drop) {
			const result = read();
			if (result.status !== "ok") {
				if (result.status === "invalid_handle" || result.status === "closed") drops.delete(id);
				return;
			}
			const effect = accepted(action[0]!, drop.mask);
			if (!effect || !Number.isFinite(x[0]) || !Number.isFinite(y[0])) continue;
			try {
				drop.handler({ path: result.path, x: x[0]!, y: y[0]!, action: effect });
			} catch (error) {
				console.error("File drop handler failed", error);
			}
		}
	}

	function schedule(id: number) {
		const drop = drops.get(id);
		if (!drop || drop.queued) return;
		drop.queued = true;
		queueMicrotask(() => drain(id, drop));
	}

	function setFileDrop(id: number, handler: Drop["handler"] | null, actions: readonly FileDragAction[]): FileDropStatus {
		const api = symbols();
		if (!api) return "unavailable";
		if (handler === null) {
			const status = statuses[api.electrobunSetFileDrop(id, 0, null)] ?? "failed";
			if (status === "ok" || status === "invalid_handle" || status === "closed") drops.delete(id);
			return status;
		}
		const mask = actionMask(actions);
		if (!mask || typeof handler !== "function") return "invalid_argument";
		dropWake ??= makeDropWake(schedule);
		if (!dropWake.ptr) return "unavailable";
		const status = statuses[api.electrobunSetFileDrop(id, mask, dropWake.ptr)] ?? "failed";
		if (status === "ok") {
			drops.set(id, { handler, mask, queued: false });
			// A synchronous wake during registration could precede drops.set.
			schedule(id);
		}
		return status;
	}

	function finish(token: bigint, reason?: "closed" | "invalid_handle") {
		const drag = drags.get(token);
		if (!drag) return;
		const api = symbols()!;
		let result: FileDragResult;
		if (reason) result = { status: reason };
		else {
			const action = new Uint32Array(1);
			const code = api.electrobunReadDragFiles(drag.id, token, action);
			if (statuses[code] === "would_block") return;
			const effect = accepted(action[0]!, drag.mask);
			result = code === 0 && effect ? { status: "ok", action: effect } : failure(code);
		}
		drags.delete(token);
		api.electrobunReleaseDragFiles(drag.id, token);
		drag.resolve(result);
	}

	async function dragFiles(id: number, paths: readonly string[], actions: readonly FileDragAction[]): Promise<FileDragResult> {
		const api = symbols();
		if (!api) return { status: "unavailable" };
		const mask = actionMask(actions);
		const packed = mask && packPaths(paths);
		if (!packed) return { status: "invalid_argument" };
		dragWake ??= makeDragWake(wake);
		if (!dragWake.ptr) return { status: "unavailable" };
		const out = new BigUint64Array(1);
		const code = api.electrobunDragFilesWithWake(id, packed.data, packed.count, mask, dragWake.ptr, out);
		const token = out[0]!;
		if (code !== 0 || !token) return failure(code);
		return new Promise<FileDragResult>(resolve => drags.set(token, { id, mask, resolve }));
	}

	function close(id: number) {
		if (drops.delete(id)) symbols()!.electrobunSetFileDrop(id, 0, null);
		for (const [token, drag] of drags) if (drag.id === id) finish(token, "invalid_handle");
	}

	function stop() {
		for (const id of drops.keys()) setFileDrop(id, null, []);
		drops.clear();
		for (const token of drags.keys()) finish(token, "closed");
	}

	return { setFileDrop, dragFiles, close, stop };
}
