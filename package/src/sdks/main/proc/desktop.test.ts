import { expect, test } from "bun:test";
import { ptr, toArrayBuffer, type Pointer } from "bun:ffi";
import { listWindowIds, readClipboardImage } from "./desktop";

function setCount(pointer: Pointer, count: number) {
	new Uint32Array(toArrayBuffer(pointer, 0, 4))[0] = count;
}

test("window enumeration distinguishes missing Core support and an empty snapshot", () => {
	expect(listWindowIds(undefined)).toBeNull();
	expect(listWindowIds((_ids, _capacity, count) => {
		setCount(count, 0);
		return 0;
	})).toEqual([]);
});

test("enumeration retries growth and respects the newest count when windows close", () => {
	let calls = 0;
	const ids = listWindowIds((out, capacity, count) => {
		calls++;
		if (capacity < 20) {
			setCount(count, 20);
			return 7;
		}
		new Uint32Array(toArrayBuffer(out, 0, 8)).set([11, 0xffffffff]);
		setCount(count, 2);
		return 0;
	});
	expect(calls).toBe(2);
	expect(ids).toEqual([11, 0xffffffff]);
});

test("enumeration reports Core failure and bounds retries", () => {
	expect(() => listWindowIds(() => 4)).toThrow("Core status 4");
	expect(() => listWindowIds((_out, capacity, count) => {
		setCount(count, capacity + 1);
		return 7;
	})).toThrow("kept growing");
});

test("clipboard data outlives its native allocation, including images above 16 MiB", () => {
	const data = new Uint8Array((16 << 20) + 1);
	data[0] = 137;
	data[data.length - 1] = 34;
	let releases = 0;
	const image = readClipboardImage({
		clipboardReadImage(size) {
			new BigUint64Array(toArrayBuffer(size, 0, 8))[0] = BigInt(data.length);
			return ptr(data);
		},
		clipboardFreeImage(address) {
			expect(address).toBe(ptr(data));
			releases++;
			data.fill(0);
		},
	});
	expect(releases).toBe(1);
	expect(image?.length).toBe(data.length);
	expect(image?.[0]).toBe(137);
	expect(image?.[data.length - 1]).toBe(34);
});

test("release on zero size or copy failure, never on a null pointer", () => {
	const data = new Uint8Array(1);
	let releases = 0;
	const clipboardFreeImage = () => { releases++; };
	expect(readClipboardImage({ clipboardReadImage: () => null, clipboardFreeImage })).toBeNull();
	expect(releases).toBe(0);
	expect(readClipboardImage({ clipboardReadImage: () => ptr(data), clipboardFreeImage })).toBeNull();
	expect(releases).toBe(1);
	expect(() => readClipboardImage({
		clipboardReadImage(size) {
			new BigUint64Array(toArrayBuffer(size, 0, 8))[0] = 1n << 60n;
			return ptr(data);
		},
		clipboardFreeImage,
	})).toThrow("Invalid clipboard image size");
	expect(releases).toBe(2);
});

test("an older wrapper without the release operation cannot transfer ownership safely", () => {
	expect(readClipboardImage(undefined)).toBeNull();
});
