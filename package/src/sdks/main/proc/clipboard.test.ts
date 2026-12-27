import { expect, test } from "bun:test";
import { ptr } from "bun:ffi";
import { resolve } from "node:path";
import { createClipboard, type ClipboardContent } from "./clipboard";

const path = resolve("目录/絵 one.txt");
const png = new Uint8Array(Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=", "base64"));

test("publishes all representations atomically and never falls back to a partial write", () => {
	let calls = 0;
	const api = createClipboard(() => ({
		electrobunWriteClipboard(text, html, bytes, length, files, count) {
			calls++;
			expect(text).toEqual(new Uint8Array([0]));
			expect(new TextDecoder().decode(html!)).toEqual("<p>絵</p>\0");
			expect(bytes).toBe(png);
			expect(length).toBe(png.length);
			expect(count).toBe(1);
			const offset = Number(new BigUint64Array(files!.buffer, 0, count)[0]! - BigInt(ptr(files!)));
			expect(new TextDecoder().decode(files!.subarray(offset))).toBe(path + "\0");
			return 1;
		},
		electrobunReadClipboard() { throw new Error("unexpected read"); },
	}));
	expect(api.write({ text: "", html: "<p>絵</p>", png, files: [path] })).toBe("unavailable");
	expect(calls).toBe(1);
});

test("rejects invalid or excessive writes without touching native storage", () => {
	const api = createClipboard(() => { throw new Error("unexpected native access"); });
	for (const content of [
		{}, { html: "<p>" }, { text: "a\0b" }, { text: "\ud800" }, { text: "é".repeat(2 ** 21 + 1) },
		{ text: "", html: null }, { png: new Uint8Array() }, { png: new Uint8Array([137, 80]) }, { files: [] }, { files: ["relative"] },
		{ files: new Array(65).fill(path) }, { files: [path + "é".repeat(65536)] },
		{ text: "valid", rtf: "unknown" },
	]) expect(api.write(content as ClipboardContent)).toBe("invalid_argument");
	const old = createClipboard(() => undefined);
	expect(old.write({ text: "OK" })).toBe("unavailable");
	expect(old.read("html")).toEqual({ status: "unavailable" });
});

test("reads one requested representation, preserves empty data and rejects corrupt bytes", () => {
	let value: Uint8Array = new Uint8Array();
	const requested: number[] = [];
	const api = createClipboard(() => ({
		electrobunReadClipboard(format, dst, _capacity, used) {
			requested.push(format);
			dst.set(value);
			used[0] = value.length;
			return 0;
		},
		electrobunWriteClipboard() { throw new Error("unexpected write"); },
	}));
	expect(api.read("text")).toEqual({ status: "ok", value: "" });
	value = new TextEncoder().encode("<p>絵</p>");
	expect(api.read("html")).toEqual({ status: "ok", value: "<p>絵</p>" });
	value = png;
	const result = api.read("png");
	if (result.status !== "ok") throw new Error(result.status);
	expect(result.value.buffer.byteLength).toBe(png.length);
	expect(result.value).toEqual(new Uint8Array(png));
	value = new TextEncoder().encode(JSON.stringify([path]));
	expect(api.read("files")).toEqual({ status: "ok", value: [path] });
	value = new TextEncoder().encode('["relative"]');
	expect(api.read("files")).toEqual({ status: "failed" });
	value = new Uint8Array([0xff]);
	expect(api.read("text")).toEqual({ status: "failed" });
	expect(api.read("toString" as "text")).toEqual({ status: "invalid_argument" });
	expect(requested).toEqual([1, 2, 4, 8, 8, 1]);
});

test("bounds retries and allocations if clipboard ownership changes during reads", () => {
	let calls = 0;
	let size = 6000;
	let status = 7;
	const api = createClipboard(() => ({
		electrobunReadClipboard(_format, dst, capacity, used) {
			calls++;
			used[0] = size > capacity ? size++ : 1;
			if (size > capacity) return 7;
			dst[0] = 65;
			return status;
		},
		electrobunWriteClipboard() { throw new Error("unexpected write"); },
	}));
	expect(api.read("html")).toEqual({ status: "buffer_too_small" });
	expect(calls).toBe(3);
	size = 0xffffffff;
	expect(api.read("png")).toEqual({ status: "failed" });
	expect(calls).toBe(4);
	size = 1;
	status = 2;
	expect(api.read("files")).toEqual({ status: "denied" });
	status = 0;
	expect(api.read("text")).toEqual({ status: "ok", value: "A" });
});
