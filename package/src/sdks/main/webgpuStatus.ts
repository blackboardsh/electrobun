import { JSCallback, ptr, type Pointer } from "bun:ffi";

type Symbols = {
	wgpuBufferMapStatusCallbackShim(): Pointer | bigint | null;
	wgpuQueueWorkDoneStatusCallbackShim(): Pointer | bigint | null;
};
type Notify = (status: number, requestId: number) => void;

function createStatusCallbacks(symbols: Symbols | undefined, receiveStatus: Notify) {
	if (symbols) {
		const map = symbols.wgpuBufferMapStatusCallbackShim();
		const queue = symbols.wgpuQueueWorkDoneStatusCallbackShim();
		if (map && queue) return {
			native: { map, queue },
			notify: new JSCallback(receiveStatus, {
				args: ["u32", "ptr"], returns: "void", threadsafe: true,
			}),
		};
	}

	// Older wrappers forward Dawn's callback verbatim. Microsoft x64 passes
	// the 16-byte WGPUStringView indirectly. SysV x64 and AArch64 pass its
	// data and length in two integer slots, including on Windows ARM64.
	const indirect = process.platform === "win32" && process.arch === "x64";
	return {
		native: null,
		notify: new JSCallback(
			indirect
				? (status, _message, id, _unused) => receiveStatus(status, id)
				: (status, _data, _length, id, _unused) => receiveStatus(status, id),
			{
				args: indirect ? ["u32", "ptr", "ptr", "ptr"] : ["u32", "ptr", "u64", "ptr", "ptr"],
				returns: "void",
				threadsafe: true,
			},
		),
	};
}

// One private callback lives with this worker. A timeout discards only its
// token. Dawn may still call notify long after a queue or buffer is gone.
export function createWebgpuStatusWriter(load: () => Symbols | undefined, receive: Notify) {
	let callbacks: ReturnType<typeof createStatusCallbacks> | undefined;
	return (kind: "map" | "queue", requestId: number) => {
		const { native, notify } = callbacks ??= createStatusCallbacks(load(), receive);
		const callback = notify.ptr;
		if (!callback) throw new Error("WebGPU callback unavailable");
		// Both Dawn callback-info structures have this same 64-bit layout.
		const buffer = new ArrayBuffer(40);
		const view = new DataView(buffer);
		view.setUint32(8, 3, true); // WGPUCallbackMode_AllowSpontaneous
		view.setBigUint64(16, BigInt(native?.[kind] ?? callback), true);
		view.setBigUint64(24, BigInt(requestId), true);
		view.setBigUint64(32, native ? BigInt(callback) : 0n, true);
		return { buffer, ptr: ptr(buffer) };
	};
}
