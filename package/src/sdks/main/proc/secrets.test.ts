import { expect, test } from "bun:test";
import { createSecrets } from "./secrets";

test("lazy resolution and unavailable Core never fall back", () => {
	let lookups = 0;
	const secrets = createSecrets(() => { lookups++; return undefined; });
	expect(lookups).toBe(0);
	expect(secrets.get("a")).toEqual({ status: "unavailable" });
	expect(secrets.set("a", Uint8Array.of(0))).toBe("unavailable");
	expect(secrets.delete("a")).toBe("unavailable");
	expect(lookups).toBe(3);
});

test("invalid keys and binary lengths are rejected before symbol resolution", () => {
	let lookups = 0;
	const secrets = createSecrets(() => { lookups++; return undefined; });
	for (const key of ["", "a\0b", "\uD800", "z".repeat(257), "紀".repeat(86)]) {
		expect(secrets.get(key)).toEqual({ status: "invalid_argument" });
		expect(secrets.set(key, Uint8Array.of(0))).toBe("invalid_argument");
		expect(secrets.delete(key)).toBe("invalid_argument");
	}
	for (const data of [new Uint8Array(0), new Uint8Array(2049), [1], null, "text"]) {
		expect(secrets.set("a", data as Uint8Array)).toBe("invalid_argument");
	}
	expect(lookups).toBe(0);
});

test("one binary get, set and delete preserve ABI bounds and wipe all temporary memory", () => {
	const scratch: (Uint8Array | Uint32Array)[] = [];
	const calls: number[][] = [];
	const key = "🦋".repeat(64);
	const input = Uint8Array.of(37, 0, 255);
	let copied = false;
	const secrets = createSecrets(() => (op, bytes, keyLength, data, length, used) => {
		calls.push([op, bytes.length, keyLength, length, data?.length ?? -1, used.length]);
		scratch.push(bytes, used);
		if (data) scratch.push(data);
		if (op === 1) {
			data!.fill(66);
			data!.set(input);
			used[0] = input.length;
		}
		if (op === 2) {
			copied = data !== input && data!.every((n, i) => n === input[i]);
			data!.fill(99);
		}
		return 0;
	});
	const result = secrets.get(key);
	expect(result.status).toBe("ok");
	if (result.status !== "ok") return;
	expect(result.value).toEqual(input);
	expect(result.value.buffer.byteLength).toBe(input.length);
	expect(secrets.set(key, input)).toBe("ok");
	expect(copied).toBe(true);
	expect(input.every((n, i) => result.value[i] === n)).toBe(true);
	expect(secrets.delete(key)).toBe("ok");
	expect(calls).toEqual([[1, 256, 256, 2048, 2048, 1], [2, 256, 256, 3, 3, 1], [3, 256, 256, 0, -1, 1]]);
	expect(scratch.every(buffer => buffer.every(byte => byte === 0))).toBe(true);
	result.value.fill(0);
	input.fill(0);
});

test("valid limits and malformed native output never disclose unused bytes", () => {
	for (const count of [0, 1, 2048, 2049, 0xffffffff]) {
		const secrets = createSecrets(() => (_op, _key, _keyLength, data, _length, used) => {
			data?.fill(37);
			used[0] = count;
			return 0;
		});
		const read = secrets.get("a");
		if (count === 1 || count === 2048) {
			expect(read.status).toBe("ok");
			if (read.status === "ok") {
				expect(read.value.length).toBe(count);
				read.value.fill(0);
			}
		} else expect(read).toEqual({ status: "failed" });
		expect(secrets.delete("a")).toBe(count ? "failed" : "ok");
		expect(secrets.set("a", new Uint8Array(2048))).toBe(count ? "failed" : "ok");
	}
});

test("status-only failures and thrown exceptions cannot leak messages or retain data", () => {
	for (const [code, status] of [
		[1, "unavailable"], [2, "denied"], [3, "cancelled"], [4, "failed"], [5, "invalid_argument"],
		[6, "failed"], [8, "would_block"], [10, "not_found"], [11, "locked"], [999, "failed"], [-1, "failed"],
	] as const) {
		const scratch: Uint8Array[] = [];
		const secrets = createSecrets(() => (_op, key, _keyLength, data) => {
			scratch.push(key);
			if (data) scratch.push(data.fill(71));
			if (code === -1) throw new Error("stub failure details");
			return code;
		});
		expect(secrets.get("a")).toEqual({ status });
		expect(secrets.delete("a")).toBe(status);
		expect(secrets.set("a", Uint8Array.of(0))).toBe(code === 10 ? "failed" : status);
		expect(scratch.every(buffer => buffer.every(byte => byte === 0))).toBe(true);
	}
});
