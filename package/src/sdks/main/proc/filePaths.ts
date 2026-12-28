import { ptr } from "bun:ffi";
import { isAbsolute } from "node:path";
import { maxPath } from "./filePathResult";

function checkPaths(paths: unknown, encoded?: Uint8Array[]) {
	if (!Array.isArray(paths)) return;
	const count = paths.length;
	if (!count || count > 64) return;
	const encoder = encoded && new TextEncoder();
	let total = 0;
	for (let i = 0; i < count; i++) {
		const path = paths[i];
		if (typeof path !== "string" || path.length > maxPath || !isAbsolute(path) ||
			/[\0\uD800-\uDFFF]/u.test(path)) return;
		const bytes = encoder?.encode(path);
		const length = bytes?.length ?? Buffer.byteLength(path, "utf8");
		total += length;
		if (length > maxPath || total > 1048576) return;
		if (bytes) encoded!.push(bytes);
	}
	return total;
}

export function validPaths(paths: unknown): paths is string[] {
	return checkPaths(paths) !== undefined;
}

// On supported 64-bit targets put the pointer table and all its NUL-terminated
// strings in one allocation. Passing it directly keeps every pointer alive.
export function packPaths(paths: readonly string[]) {
	const strings: Uint8Array[] = [];
	const total = checkPaths(paths, strings);
	if (total === undefined) return;
	const count = strings.length;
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
