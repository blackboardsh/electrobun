import { CFunction, ptr, type Pointer } from "bun:ffi";
import { mock } from "bun:test";
import assert from "node:assert/strict";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";

let supported = true;
let rejectTray = true;
let next = 0;
let sinkMode: "missing" | "ok" | "fail" | "duplicate" | "empty" | "oversized" | "reenter" = "missing";
let sinkCalls = 0;
function copyTo(id: number, format: number, quality: number, context: Uint8Array, callback: Pointer) {
	assert.equal(id, 1);
	assert.ok(format === 2 || format === 3);
	assert.equal(quality, format === 2 ? 0 : 90);
	sinkCalls++;
	const emit = CFunction({ ptr: callback, args: ["ptr", "ptr", "u32"], returns: "u32" });
	const borrowed = new Uint8Array(5000).fill(format);
	if (sinkMode === "empty") return 0;
	if (sinkMode === "reenter" && format === 2) assert.equal(image.copy("jpeg")[0], 3);
	const code = emit(ptr(context), ptr(borrowed), sinkMode === "oversized" ? 0xffffffff : borrowed.length);
	borrowed.fill(0);
	if (sinkMode === "duplicate") return emit(ptr(context), ptr(borrowed), borrowed.length);
	return sinkMode === "fail" ? 5 : code;
}
let length = 5000;
const released: number[] = [];
const published: number[] = [];
const transforms: number[][] = [];
const abi = {
	electrobunImageCreate(bytes: Uint8Array, n: number, w: number, h: number, scale: number, out: Uint32Array) {
		assert.deepEqual([bytes.length, n, w, h, scale], [8, 8, 2, 1, 2000]);
		out[0] = ++next;
		return 0;
	},
	electrobunImageInfo(_id: number, out: Uint32Array) {
		out.set([2, 1, 2000]);
		return 0;
	},
	electrobunImageTransform(id: number, op: number, x: number, y: number, w: number, h: number, out: Uint32Array) {
		transforms.push([id, op, x, y, w, h]);
		out[0] = ++next;
		return 0;
	},
	electrobunImageCopy(_id: number, kind: number, quality: number, dst: Uint8Array, capacity: number, used: Uint32Array) {
		assert.equal(capacity, dst.length);
		assert.equal(quality, kind === 3 ? 91 : 0);
		used[0] = kind === 1 ? 8 : length;
		if (capacity < used[0]) return 7;
		dst.fill(42);
		return 0;
	},
	electrobunImageRelease(id: number) {
		released.push(id);
		return 0;
	},
};

mock.module("../proc/native", () => ({ ffi: {
	images: {
		core: () => supported ? abi : undefined,
		copyTo: () => sinkMode === "missing" ? undefined : copyTo,
		decoder: () => (bytes: Uint8Array, n: number, edge: number, scale: number, out: Uint32Array) => {
			assert.deepEqual([bytes.length, n, edge, scale], [3, 3, 128, 1000]);
			out[0] = ++next;
			return 0;
		},
		clipboard: () => (id: number) => { published.push(id); return 0; },
		tray: () => (tray: number, id: number) => {
			assert.deepEqual([tray, id], [8, 1]);
			return rejectTray ? 4 : 0;
		},
	},
	request: { createTray: () => 8, removeTray: () => {} },
} }));
mock.module("../core/Paths", () => ({ VIEWS_FOLDER: "." }));

const { NativeImage } = await import("../core/NativeImage");
const { Tray } = await import("../core/Tray");
const bytes = new Uint8Array(8);
const invalid = /invalid_argument/;
assert.throws(() => NativeImage.fromRGBA(bytes, 0, 2), invalid);
assert.throws(() => NativeImage.fromRGBA(bytes, 2, 1, 16001), invalid);
assert.throws(() => NativeImage.fromRGBA(bytes, 2.5, 1), invalid);
assert.throws(() => NativeImage.fromRGBA(bytes, 1, 1), invalid);
assert.throws(() => NativeImage.decode(bytes, { maxEdge: 8193 }), invalid);
assert.throws(() => NativeImage.decode(new Uint8Array()), invalid);
assert.equal(next, 0);

const image = NativeImage.fromRGBA(bytes, 2, 1, 2000);
assert.deepEqual(image.info(), { width: 2, height: 1, scale: 2000 });
assert.equal(JSON.stringify(image), "{}");
assert.throws(() => image.withScale(0), invalid);
assert.throws(() => image.crop(-1, 0, 1, 1), invalid);
assert.throws(() => image.resize(8192, 8192), invalid);
assert.throws(() => image.copy("png", 1), invalid);
assert.throws(() => image.copy("jpeg", 101), invalid);
assert.deepEqual(image.copy("rgba"), new Uint8Array(8).fill(42));
assert.equal(image.copy("png").length, 5000);
length = 93;
assert.equal(image.copy("jpeg", 91).buffer.byteLength, 93);
length = 0xffffffff;
assert.throws(() => image.copy("png"), /buffer_too_small/);

// Independent optional ABI. An encoded result larger than the legacy initial
// capacity must take one call, and stay intact after native storage changes.
sinkMode = "ok";
assert.deepEqual(image.copy("png"), new Uint8Array(5000).fill(2));
assert.equal(sinkCalls, 1);
assert.deepEqual(image.copy("rgba"), new Uint8Array(8).fill(42));
assert.equal(sinkCalls, 1);
sinkMode = "fail";
assert.throws(() => image.copy("jpeg"), /invalid_argument/);
for (const mode of ["empty", "duplicate", "oversized"] as const) {
	sinkMode = mode;
	assert.throws(() => image.copy("png"), /failed/);
}
sinkMode = "reenter";
assert.equal(image.copy("png")[0], 2);

const tray = new Tray({ image: "original.png" });
assert.throws(() => tray.setNativeImage(image), /failed/);
assert.equal(tray.image, "original.png");
rejectTray = false;
tray.setNativeImage(image);
assert.equal(tray.image, "");
image.writeClipboard();
assert.deepEqual(published, [1]);
image.resize(8, 6).release();
image.crop(1, 0, 1, 1).release();
image.withScale(1000)[Symbol.dispose]();
assert.deepEqual(transforms, [[1, 1, 0, 0, 8, 6], [1, 2, 1, 0, 1, 1], [1, 3, 0, 0, 1000, 0]]);
image.release();
image.release();
assert.deepEqual(released, [2, 3, 4, 1]);
assert.throws(() => image.info(), /invalid_handle/);
assert.throws(() => tray.setNativeImage(image), /invalid_handle/);
tray.remove();

const folder = mkdtempSync(join(tmpdir(), "eb-image-"));
try {
	const path = join(folder, "image 絵.png");
	writeFileSync(path, bytes.subarray(0, 3));
	NativeImage.fromFile(path, { maxEdge: 128 }).release();
	assert.equal(released.at(-1), 5);
	supported = false;
	assert.throws(() => NativeImage.fromFile(join(folder, "missing")), /unavailable/);
	assert.throws(() => NativeImage.fromRGBA(bytes, 2, 1, 2000), /unavailable/);
} finally {
	rmSync(folder, { recursive: true, force: true });
}
