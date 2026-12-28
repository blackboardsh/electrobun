// Run with Bun and the path to the test-only wgpu_status_ffi shared library.
// The fixture exercises the SDK writer directly, without loading app bindings.
import { dlopen } from "bun:ffi";
import assert from "node:assert/strict";
import { resolve } from "node:path";
import { createWebgpuStatusWriter } from "../webgpuStatus";

const path = process.argv[2];
if (!path) throw new Error("Expected the WebGPU status fixture library path");
const library = dlopen(resolve(path), {
	wgpuBufferMapStatusCallbackShim: { args: [], returns: "ptr" },
	wgpuQueueWorkDoneStatusCallbackShim: { args: [], returns: "ptr" },
	deliverStatus: { args: ["ptr", "u32", "u32"], returns: "i32" },
	joinStatus: { args: [], returns: "void" },
});
const { symbols } = library;

try {
	for (const typed of [true, false]) {
		let delivered = Promise.withResolvers<[number, number]>();
		const write = createWebgpuStatusWriter(
			() => typed ? symbols : undefined,
			(status, token) => delivered.resolve([status, token]),
		);
		for (const [kind, background, expected, token] of [
			["queue", 0, 1, 1],
			["map", 0, 3, 2],
			["queue", 1, 2, 0x100000001],
			["map", 1, 1, 0x100000002],
		] as const) {
			delivered = Promise.withResolvers<[number, number]>();
			const info = write(kind, token);
			assert.equal(new DataView(info.buffer).getBigUint64(32, true) !== 0n, typed);
			const timer = setTimeout(() => delivered.reject(new Error("Missing " + kind + " callback")), 3000);
			try {
				assert.equal(symbols.deliverStatus(info.ptr, Number(kind === "queue"), background), 1);
				void info.buffer;
				assert.deepEqual(await delivered.promise, [expected, token]);
			} finally {
				clearTimeout(timer);
				symbols.joinStatus();
			}
		}
	}
} finally {
	library.close();
}
console.log("PASS real Bun WebGPU callbacks on caller and worker threads, typed and legacy");
