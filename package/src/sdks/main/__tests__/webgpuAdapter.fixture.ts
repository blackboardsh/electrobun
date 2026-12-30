import { expect, mock, spyOn, test } from "bun:test";
import * as ffi from "bun:ffi";

const callbacks = new Map<number, (...args: any[]) => void>();
const callbackArgs = new Map<number, string[]>();
const legacy = process.env["ELECTROBUN_TEST_WGPU_LEGACY"] === "1";
let callbackId = 100;
mock.module("bun:ffi", () => ({
	...ffi,
	JSCallback: class {
		ptr: number;
		constructor(callback: (...args: any[]) => void, options: { args: string[] }) {
			this.ptr = callbackId++;
			callbacks.set(this.ptr, callback);
			callbackArgs.set(this.ptr, options.args);
		}
	},
}));
const view = (pointer: number, size: number) => new DataView(ffi.toArrayBuffer(pointer, 0, size));
const entryPoint = (descriptor: DataView, offset: number) => {
	const pointer = Number(descriptor.getBigUint64(offset, true));
	const length = descriptor.getBigUint64(offset + 8, true);
	if (!pointer) return length === 0xffffffffffffffffn ? undefined : "";
	return new TextDecoder().decode(ffi.toArrayBuffer(pointer, 0, Number(length)));
};
const readCallback = (pointer: number, typed: number) => {
	const descriptor = view(pointer, 40);
	const target = Number(descriptor.getBigUint64(16, true));
	const request = Number(descriptor.getBigUint64(24, true));
	const notify = Number(descriptor.getBigUint64(32, true));
	return {
		request,
		complete(success: boolean) {
			const status = success ? 1 : 2;
			if (!legacy) {
				expect(target).toBe(typed);
				expect(callbackArgs.get(notify)).toEqual(["u32", "ptr"]);
				callbacks.get(notify)!(status, request);
			} else if (process.platform === "win32" && process.arch === "x64") {
				expect(callbackArgs.get(target)).toEqual(["u32", "ptr", "ptr", "ptr"]);
				callbacks.get(target)!(status, 0x100, request, 0);
			} else {
				expect(callbackArgs.get(target)).toEqual(["u32", "ptr", "u64", "ptr", "ptr"]);
				callbacks.get(target)!(status, 0x100, 42n, request, 0);
			}
		},
	};
};
const mapCalls: Array<ReturnType<typeof readCallback>> = [];
const workCalls: Array<ReturnType<typeof readCallback>> = [];
const workDone = (index: number, success: boolean) => workCalls[index]!.complete(success);
const complete = (index: number, success: boolean) => mapCalls[index]!.complete(success);
let mapThrows = false;
const pipelineEntries: unknown[] = [];
const sizes: Array<[number, number]> = [];
const mappedMemory = new Uint8Array(16);
const jobs: Array<{ offset: number; size: number; status: number; copies: number; frees: number }> = [];
const readback = {
	wgpuBufferReadbackBeginCopyShim(_buffer: number, offset: bigint, size: bigint) {
		expect(arguments.length).toBe(3);
		return jobs.push({ offset: Number(offset), size: Number(size), status: 0, copies: 0, frees: 0 });
	},
	wgpuBufferReadbackCopyShim(handle: number, pointer: number, capacity: bigint): number {
		const job = jobs[handle - 1]!;
		job.copies++;
		if (job.frees || Number(capacity) < job.size) return 4;
		new Uint8Array(ffi.toArrayBuffer(pointer, 0, job.size)).set(
			mappedMemory.subarray(job.offset, job.offset + job.size),
		);
		return 1;
	},
};
const ready = () => {
	if (legacy) complete(mapCalls.length - 1, true);
	else jobs.at(-1)!.status = 1;
};
const symbols = {
	wgpuDeviceGetQueue: () => 12,
	wgpuQueueRelease: () => {},
	wgpuDeviceDestroy: () => {},
	wgpuDeviceRelease: () => {},
	wgpuDeviceCreateBuffer: () => 23,
	wgpuBufferGetMappedRange: () => ffi.ptr(mappedMemory),
	wgpuBufferGetConstMappedRange: (_buffer: number, offset: bigint) => ffi.ptr(mappedMemory, Number(offset)),
	wgpuBufferGetMapState: () => 2,
	wgpuDeviceTick: () => {},
	wgpuInstanceProcessEvents: () => {},
	wgpuBufferUnmap: () => {},
	wgpuBufferDestroy: () => {},
	wgpuBufferRelease: () => {},
	wgpuDeviceCreateRenderPipeline: (_device: number, pointer: number) => {
		const descriptor = view(pointer, 168);
		const fragment = view(Number(descriptor.getBigUint64(160, true)), 64);
		pipelineEntries.push([entryPoint(descriptor, 48), entryPoint(fragment, 16)]);
		return 32;
	},
	wgpuDeviceCreateComputePipeline: (_device: number, pointer: number) => {
		pipelineEntries.push(entryPoint(view(pointer, 80), 48));
		return 33;
	},
	wgpuCreateInstance: () => 40,
	wgpuSurfaceGetCapabilities: () => {},
	wgpuTextureRelease: () => {},
};
const bridge = {
	bufferReadbackStatus: (handle: number) => jobs[handle - 1]!.status,
	bufferReadbackFree: (handle: number) => { jobs[handle - 1]!.frees++; },
	bufferReadSyncInto: () => 1,
	queueOnSubmittedWorkDone: (_queue: number, pointer: number) => {
		workCalls.push(readCallback(pointer, 310));
		return 1n;
	},
	bufferMapAsync: (_buffer: number, _mode: bigint, _offset: bigint, _size: bigint, pointer: number) => {
		if (mapThrows) throw new Error("injected FFI error");
		mapCalls.push(readCallback(pointer, 311));
		return 1n;
	},
	createSurfaceForView: () => 41,
	surfaceCapabilitiesFreeMembers: () => {},
	surfaceConfigure: (_surface: number, pointer: number) => {
		const config = view(pointer, 64);
		sizes.push([config.getUint32(32, true), config.getUint32(36, true)]);
	},
	surfaceGetCurrentTexture: (_surface: number, pointer: number) => {
		const texture = view(pointer, 24);
		texture.setBigUint64(8, 42n, true);
		texture.setUint32(16, 1, true);
	},
	surfacePresent: () => {},
};
class FakeView {
	ptr = 45;
	constructor(public id: number, public frame: { width: number; height: number }) {}
}
class FakeWindow {
	wgpuView = { ptr: 46 };
	wgpuViewId = 200;
	getSize() { return { width: 320, height: 240 }; }
}
mock.module("../webGPU", () => ({ default: { native: { symbols } } }));
mock.module("../proc/native", () => ({
	WGPUBridge: bridge,
	webgpuReadbackSymbols: () => legacy ? undefined : readback,
	webgpuStatusSymbols: () => legacy ? undefined : {
		wgpuQueueWorkDoneStatusCallbackShim: () => 310,
		wgpuBufferMapStatusCallbackShim: () => 311,
	},
}));
mock.module("../core/WGPUView", () => ({ WGPUView: FakeView }));
mock.module("../core/GpuWindow", () => ({ GpuWindow: FakeWindow }));
const { webgpu, GPUDevice, GPUBuffer } = await import("../webgpuAdapter");
const device = () => new GPUDevice(11);

test("install exposes numeric browser flags and preserves an existing namespace", () => {
	webgpu.install();
	const g = globalThis as any;
	expect(g.GPUBufferUsage.UNIFORM | g.GPUBufferUsage.COPY_DST).toBe(0x48);
	expect(g.GPUTextureUsage.RENDER_ATTACHMENT | g.GPUTextureUsage.COPY_SRC).toBe(0x11);
	expect(g.GPUShaderStage.VERTEX | g.GPUShaderStage.FRAGMENT).toBe(3);
	expect(g.GPUMapMode.READ).toBe(1);
	expect(g.GPUColorWrite.ALL).toBe(15);
	const existing = { READ: 1, WRITE: 2 };
	g.GPUMapMode = existing;
	webgpu.install();
	expect(g.GPUMapMode).toBe(existing);
});

test("overlapping queue completions settle only their own submission", async () => {
	const { queue } = device();
	const start = workCalls.length;
	const first = queue.onSubmittedWorkDone();
	const second = queue.onSubmittedWorkDone();
	expect(workCalls[start]!.request).not.toBe(workCalls[start + 1]!.request);
	workDone(start + 1, false);
	workDone(start, true);
	expect(await Promise.all([first, second])).toEqual([true, false]);
});

test("one scalar callback separates map requests from queue fences", async () => {
	const owner = device();
	const buffer = new GPUBuffer(12, 16, 1n, owner);
	const pending = buffer.mapAsync(1);
	const work = owner.queue.onSubmittedWorkDone();
	expect(callbacks.size).toBe(1);
	expect(mapCalls.at(-1)!.request).not.toBe(workCalls.at(-1)!.request);
	workDone(workCalls.length - 1, false);
	expect(await work).toBe(false);
	expect(buffer.mapState).toBe("pending");
	complete(mapCalls.length - 1, true);
	await pending;
	expect(buffer.mapState).toBe("mapped");
	buffer.unmap();
});

test("one queue poll expires only old submissions and ignores their late callbacks", async () => {
	const owner = device();
	const start = workCalls.length;
	const clock = spyOn(performance, "now").mockReturnValue(100);
	const tick = spyOn(symbols, "wgpuDeviceTick");
	try {
		const first = owner.queue.onSubmittedWorkDone();
		clock.mockReturnValue(1000);
		const second = owner.queue.onSubmittedWorkDone();
		clock.mockReturnValue(5101);
		expect(await first).toBe(false);
		expect(tick).toHaveBeenCalledTimes(1);
		workDone(start, true);
		workDone(start + 1, false);
		expect(await second).toBe(false);
	} finally {
		owner.destroy();
		tick.mockRestore();
		clock.mockRestore();
	}
});

test("device destruction cancels all fences and callbacks cannot follow a reused address", async () => {
	const owner = device();
	const start = workCalls.length;
	const pending = [owner.queue.onSubmittedWorkDone(), owner.queue.onSubmittedWorkDone()];
	owner.destroy();
	expect(await Promise.all(pending)).toEqual([false, false]);
	expect(await owner.queue.onSubmittedWorkDone()).toBe(false);
	const replacement = device().queue.onSubmittedWorkDone();
	workDone(start, true);
	workDone(start + 1, true);
	workDone(start + 2, false);
	expect(await replacement).toBe(false);
});

test("inline, rejected and throwing native submissions leave the next fence usable", async () => {
	const { queue } = device();
	const submit = bridge.queueOnSubmittedWorkDone;
	const native = spyOn(bridge, "queueOnSubmittedWorkDone");
	try {
		native.mockImplementationOnce((queue, pointer) => {
			const future = submit(queue, pointer);
			workDone(workCalls.length - 1, true);
			return future;
		});
		expect(await queue.onSubmittedWorkDone()).toBe(true);
		native.mockReturnValueOnce(0n);
		expect(await queue.onSubmittedWorkDone()).toBe(false);
		native.mockImplementationOnce(() => { throw new Error("submit failed"); });
		expect(await queue.onSubmittedWorkDone()).toBe(false);
	} finally {
		native.mockRestore();
	}
	const pending = queue.onSubmittedWorkDone();
	workDone(workCalls.length - 1, true);
	expect(await pending).toBe(true);
});

test("mapped-at-creation buffers report writable mapping and unmap/destroy reset it", () => {
	const buffer = device().createBuffer({ size: 16, usage: 0x48, mappedAtCreation: true });
	expect(buffer.mapState).toBe("mapped");
	new Uint32Array(buffer.getMappedRange())[0] = 123;
	expect(new Uint32Array(mappedMemory.buffer)[0]).toBe(123);
	buffer.unmap();
	expect(buffer.mapState).toBe("unmapped");
	const mapped = new GPUBuffer(24, 16, 2n, device(), true);
	mapped.destroy();
	expect(mapped.mapState).toBe("unmapped");
});

test("map requests expose pending, reject concurrent maps, and resolve to mapped", async () => {
	const buffer = new GPUBuffer(25, 16, 1n, device());
	const index = mapCalls.length;
	const pending = buffer.mapAsync(1);
	expect(buffer.mapState).toBe("pending");
	await expect(buffer.mapAsync(1)).rejects.toMatchObject({ name: "OperationError" });
	expect(buffer.mapState).toBe("pending");
	complete(index, true);
	expect(await pending).toBeUndefined();
	expect(buffer.mapState).toBe("mapped");
	expect(buffer.getMappedRange().byteLength).toBe(16);
	buffer.unmap();
});

test("failed native maps and FFI failures reject and reset the state", async () => {
	const buffer = new GPUBuffer(26, 16, 1n, device());
	const index = mapCalls.length;
	const pending = buffer.mapAsync(1);
	const failure = pending.catch((error) => error);
	complete(index, false);
	expect((await failure).name).toBe("OperationError");
	expect(buffer.mapState).toBe("unmapped");
	mapThrows = true;
	try { await expect(buffer.mapAsync(1)).rejects.toThrow("injected FFI error"); }
	finally { mapThrows = false; }
	expect(buffer.mapState).toBe("unmapped");
	const native = spyOn(bridge, "bufferMapAsync").mockReturnValueOnce(0n);
	try { await expect(buffer.mapAsync(1)).rejects.toMatchObject({ name: "OperationError" }); }
	finally { native.mockRestore(); }
	expect(buffer.mapState).toBe("unmapped");
});

test("unmap and destroy cancel pending work without stale callbacks settling a remap", async () => {
	const buffer = new GPUBuffer(27, 16, 1n, device());
	const index = mapCalls.length;
	const first = buffer.mapAsync(1);
	const canceled = first.catch((error) => error);
	buffer.unmap();
	expect((await canceled).name).toBe("AbortError");
	expect(buffer.mapState).toBe("unmapped");
	const second = buffer.mapAsync(1);
	complete(index, true);
	expect(buffer.mapState).toBe("pending");
	complete(index + 1, true);
	await second;
	buffer.unmap();
	const third = buffer.mapAsync(1);
	const destroyed = third.catch((error) => error);
	buffer.destroy();
	expect((await destroyed).name).toBe("AbortError");
	complete(index + 2, true);
	expect(buffer.mapState).toBe("unmapped");
});

test("destroyed devices cannot complete a pending map successfully", async () => {
	const owner = device();
	const buffer = new GPUBuffer(28, 16, 1n, owner);
	const index = mapCalls.length;
	const pending = buffer.mapAsync(1);
	const failed = pending.catch((error) => error);
	owner.ptr = 0;
	complete(index, true);
	expect((await failed).name).toBe("AbortError");
	expect(buffer.mapState).toBe("unmapped");
});

test("reentrant device destruction during event processing prevents a stale tick", async () => {
	const owner = new GPUDevice(11, 40);
	const buffer = new GPUBuffer(29, 16, 1n, owner);
	const events = spyOn(symbols, "wgpuInstanceProcessEvents").mockImplementationOnce(() => owner.destroy());
	const tick = spyOn(symbols, "wgpuDeviceTick");
	try {
		await expect(buffer.mapAsync(1)).rejects.toMatchObject({ name: "AbortError" });
		expect(tick).not.toHaveBeenCalled();
		expect(buffer.mapState).toBe("unmapped");
	} finally {
		events.mockRestore();
		tick.mockRestore();
	}
});

test("unsafe map and read ranges fail before allocating or submitting a job", async () => {
	const buffer = new GPUBuffer(29, 16, 1n, new GPUDevice(11, 40));
	const dst = new Uint8Array(8);
	const start = [jobs.length, mapCalls.length];
	const sync = spyOn(bridge, "bufferReadSyncInto");
	try {
		for (const [offset, size] of [[-8, 4], [0, -4], [8, 12], [24, 4], [0.5, 8], [0, NaN],
			[Infinity, 4], [0, Number.MAX_SAFE_INTEGER + 1]]) {
			expect(buffer.readSync(offset, size)).toBeNull();
			expect(await buffer.readbackAsync(dst, offset, size)).toBe(0);
			await expect(buffer.mapAsync(1, offset, size)).rejects.toMatchObject({ name: "OperationError" });
		}
		for (const timeout of [-1, NaN, Infinity, Number.MAX_SAFE_INTEGER + 1]) {
			expect(await buffer.readbackAsync(dst, 0, 4, timeout)).toBe(0);
			expect(buffer.readSync(0, 4, timeout)).toBeNull();
		}
		// A short destination view cannot borrow bytes from its backing store.
		const sub = dst.subarray(0, 4);
		Object.defineProperty(sub, "byteLength", { value: 1000 });
		expect(await buffer.readbackAsync(sub, 0, 8)).toBe(0);
		expect(sync).not.toHaveBeenCalled();
		expect([jobs.length, mapCalls.length]).toEqual(start);
		expect(buffer.readSync(0, 8)?.byteLength).toBe(8);
	} finally { sync.mockRestore(); }
});

test("readback borrows its destination only for delivery and excludes overlapping maps", async () => {
	const buffer = new GPUBuffer(30, 16, 1n, device());
	const out = new Uint8Array(10).fill(200);
	mappedMemory.set([2, 3, 5, 7], 8);
	const result = buffer.readbackAsync(out.subarray(2, 8), 8, 4);
	expect(buffer.mapState).toBe("pending");
	expect(await buffer.readbackAsync(out, 0, 4)).toBe(2);
	await expect(buffer.mapAsync(1)).rejects.toMatchObject({ name: "OperationError" });
	ready();
	expect(await result).toBe(1);
	expect([...out]).toEqual([200, 200, 2, 3, 5, 7, 200, 200, 200, 200]);
	expect(buffer.mapState).toBe("unmapped");
	if (!legacy) expect(jobs.at(-1)).toMatchObject({ copies: 1, frees: 1 });
});

test("transferred and shrunken readback destinations receive no native writes", async () => {
	const buffer = new GPUBuffer(31, 16, 1n, device());
	for (const detach of [true, false]) {
		const bytes = new ArrayBuffer(8, { maxByteLength: 16 });
		const out = new Uint8Array(bytes).fill(77);
		const pending = buffer.readbackAsync(out);
		if (detach) bytes.transfer();
		else bytes.resize(4);
		ready();
		expect(await pending).toBe(2);
		expect(buffer.mapState).toBe("unmapped");
		if (!legacy) expect(jobs.at(-1)).toMatchObject({ copies: 0, frees: 1 });
		if (!detach) expect([...out]).toEqual([77, 77, 77, 77]);
	}
});

test("unmap, destruction, device loss and timeout retire pending reads exactly once", async () => {
	for (const reason of ["unmap", "destroy", "loss", "timeout"]) {
		const owner = device();
		const buffer = new GPUBuffer(32, 16, 1n, owner);
		const out = new Uint8Array(4).fill(111);
		const pending = buffer.readbackAsync(out, 0, 4, reason === "timeout" ? 0 : 2000);
		if (reason === "unmap") buffer.unmap();
		if (reason === "destroy") buffer.destroy();
		if (reason === "loss") owner.destroy();
		expect(await pending).toBe(2);
		ready(); // delivery after retirement
		expect([...out]).toEqual([111, 111, 111, 111]);
		expect(buffer.mapState).toBe("unmapped");
		if (!legacy) expect(jobs.at(-1)).toMatchObject({ copies: 0, frees: 1 });
	}
});

test("legacy completion cannot unmap a newer mapping before its continuation runs", async () => {
	if (!legacy) return;
	const buffer = new GPUBuffer(32, 16, 1n, device());
	const out = new Uint8Array(4).fill(99);
	const stale = buffer.readbackAsync(out);
	ready();
	buffer.unmap();
	const next = buffer.mapAsync(1);
	ready();
	expect(await stale).toBe(2);
	await next;
	expect(buffer.mapState).toBe("mapped");
	expect([...out]).toEqual([99, 99, 99, 99]);
	buffer.unmap();
});

test("typed readback releases completed, failed, throwing and invalid jobs", async () => {
	if (legacy) return;
	const buffer = new GPUBuffer(32, 16, 1n, device());
	const out = new Uint8Array(4);
	const status = spyOn(bridge, "bufferReadbackStatus");
	const copy = spyOn(readback, "wgpuBufferReadbackCopyShim");
	try {
		for (const input of [1, 2, 3, 4]) {
			status.mockReturnValueOnce(1);
			copy.mockReturnValueOnce(input);
			expect(await buffer.readbackAsync(out)).toBe(input === 4 ? 2 : input);
			expect(jobs.at(-1)!.frees).toBe(1);
		}
		status.mockImplementationOnce(() => { throw new Error("status failed"); });
		expect(await buffer.readbackAsync(out)).toBe(2);
		expect(jobs.at(-1)!.frees).toBe(1);
		status.mockReturnValueOnce(1);
		copy.mockImplementationOnce(() => { throw new Error("copy failed"); });
		expect(await buffer.readbackAsync(out)).toBe(2);
		expect(jobs.at(-1)!.frees).toBe(1);
	} finally {
		status.mockRestore();
		copy.mockRestore();
	}
});

test("reentrant readback destruction defers native free until delivery returns", async () => {
	if (legacy) return;
	const buffer = new GPUBuffer(33, 16, 1n, device());
	let freedDuringCopy: number | undefined;
	const destroy = spyOn(symbols, "wgpuBufferDestroy");
	const release = spyOn(symbols, "wgpuBufferRelease");
	const status = spyOn(bridge, "bufferReadbackStatus").mockReturnValueOnce(1);
	const copy = spyOn(readback, "wgpuBufferReadbackCopyShim").mockImplementationOnce(() => {
		buffer.destroy();
		buffer.destroy();
		freedDuringCopy = jobs.at(-1)!.frees + destroy.mock.calls.length + release.mock.calls.length;
		return 1;
	});
	try {
		expect(await buffer.readbackAsync(new Uint8Array(4))).toBe(2);
		expect(freedDuringCopy).toBe(0);
		expect(jobs.at(-1)!.frees).toBe(1);
		expect(destroy).toHaveBeenCalledTimes(1);
		expect(release).toHaveBeenCalledTimes(1);
	} finally {
		status.mockRestore();
		copy.mockRestore();
		destroy.mockRestore();
		release.mockRestore();
	}
});

test("omitted shader entry points reach Dawn as null while explicit names and empty strings survive", () => {
	const owner = device();
	const module = { ptr: 50, release() { this.ptr = 0; } };
	for (const entry of [undefined, "generated_entry", ""]) {
		owner.createRenderPipeline({ vertex: { module, entryPoint: entry }, fragment: { module, entryPoint: entry, targets: [{ format: "bgra8unorm" }] } });
		expect(pipelineEntries.at(-1)).toEqual([entry, entry]);
		owner.createComputePipeline({ compute: { module, ...(entry === undefined ? {} : { entryPoint: entry }) } });
		expect(pipelineEntries.at(-1)).toBe(entry);
	}
});

test("embedded view dimensions initialize the surface instead of a 1x1 fallback", () => {
	const context = webgpu.createContext(new FakeView(201, { width: 800, height: 300 }) as any).context;
	context.configure({ device: device() });
	expect(sizes.at(-1)).toEqual([800, 300]);
});

test("canvas resize reconfigures the next acquired texture and explicit size remains supported", () => {
	const canvas = webgpu.utils.createCanvasShim(new FakeWindow() as any);
	const context = canvas.getContext("webgpu")!;
	context.configure({ device: device() });
	expect(sizes.at(-1)).toEqual([320, 240]);
	context.getCurrentTexture();
	canvas.width = 640;
	canvas.height = 480;
	context.getCurrentTexture();
	expect(sizes.at(-1)).toEqual([640, 480]);
	context.configure({ device: device(), size: { width: 1024, height: 768 } });
	context.getCurrentTexture();
	expect(sizes.at(-1)).toEqual([1024, 768]);
});

test("embedded view canvas starts at its frame size and resizes the acquired surface", () => {
	const view = new FakeView(301, { width: 217, height: 113 });
	const canvas = webgpu.utils.createCanvasShim(view as any);
	const context = canvas.getContext("webgpu")!;
	context.configure({ device: device() });
	expect([canvas.width, canvas.height]).toEqual([217, 113]);
	expect(sizes.at(-1)).toEqual([217, 113]);
	view.frame = { width: 389, height: 191 };
	canvas.width = 389;
	canvas.height = 191;
	context.getCurrentTexture();
	expect(sizes.at(-1)).toEqual([389, 191]);
	expect(canvas.getBoundingClientRect()).toEqual({ left: 0, top: 0, width: 389, height: 191 });
});

test("upload subranges stay within the supplied view and use element units", () => {
	const d = device();
	const buffer = d.createBuffer({ size: 32, usage: 8 });
	const writes: number[][] = [];
	Object.assign(symbols, {
		wgpuQueueWriteBuffer(_q: number, _b: number, _offset: bigint, pointer: number, length: number) {
			writes.push([...new Uint8Array(ffi.toArrayBuffer(pointer, 0, length))]);
		},
	});
	const bytes = new Uint8Array([13, 14, 0, 0, 1, 2, 3, 4, 99, 99]);
	const values = new Uint16Array(bytes.buffer, 2, 3);
	d.queue.writeBuffer(buffer, 0, values, 1);
	d.queue.writeBuffer(buffer, 0, new DataView(bytes.buffer, 2), 2, 4);
	d.queue.writeBuffer(buffer, 0, bytes.buffer, 4, 4);
	expect(() => d.queue.writeBuffer(buffer, 0, values, 2, 2)).toThrow();
	expect(() => d.queue.writeBuffer(buffer, 0, values, 0, 1)).toThrow();
	expect(() => d.queue.writeBuffer(buffer, 0, values, -1)).toThrow();
	expect(writes).toEqual([[1, 2, 3, 4], [1, 2, 3, 4], [1, 2, 3, 4]]);
});

test("render bundles own one handle and pass 32-bit dynamic offsets", async () => {
	const { GPURenderPassEncoder } = await import("../webgpuAdapter");
	const released: number[] = [];
	const executions: number[] = [];
	Object.assign(symbols, {
		wgpuDeviceCreateRenderBundleEncoder: () => 40,
		wgpuRenderBundleEncoderSetBindGroup(_encoder: number, _index: number, _group: number, count: bigint, pointer: number) {
			expect(count).toBe(2n);
			expect(view(pointer, 8).getUint32(4, true)).toBe(512);
		},
		wgpuRenderBundleEncoderFinish: () => 41,
		wgpuRenderBundleEncoderRelease: (handle: number) => released.push(handle),
		wgpuRenderBundleRelease: (handle: number) => released.push(handle),
		wgpuRenderPassEncoderExecuteBundles(_pass: number, _count: bigint, pointer: number) {
			executions.push(Number(view(pointer, 8).getBigUint64(0, true)));
		},
	});
	const recorder = device().createRenderBundleEncoder({ colorFormats: ["rgba8unorm"] });
	recorder.setBindGroup(0, { ptr: 123 } as any, [256, 512]);
	const bundle = recorder.finish();
	expect(() => recorder.finish()).toThrow();
	const pass = new GPURenderPassEncoder(42);
	pass.executeBundles([bundle]);
	pass.executeBundles([bundle]);
	bundle.release();
	bundle.release();
	expect(() => pass.executeBundles([bundle])).toThrow();
	expect(released).toEqual([40, 41]);
	expect(executions).toEqual([41, 41]);
});
