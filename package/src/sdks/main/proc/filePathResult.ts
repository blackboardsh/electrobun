import { isAbsolute } from "node:path";
import { statuses } from "./coreStatus";

export const maxPath = 131072;
export type FilePathResult =
	| { status: "ok"; path: string }
	| { status: Exclude<typeof statuses[number], "ok"> };

export function failure(code: number): Exclude<FilePathResult, { status: "ok" }> {
	const status = statuses[code];
	return { status: status && status !== "ok" ? status : "failed" };
}

/** Reuse the scratch buffer across a single FIFO drain. */
export function createPathReader(read: (bytes: Uint8Array, length: Uint32Array) => number) {
	const decoder = new TextDecoder("utf-8", { fatal: true });
	const length = new Uint32Array(1);
	let bytes = new Uint8Array(1024);
	return (): FilePathResult => {
		length[0] = 0;
		let code = read(bytes, length);
		if (statuses[code] === "buffer_too_small") {
			if (length[0]! <= bytes.length || length[0]! > maxPath) return { status: "failed" };
			bytes = new Uint8Array(length[0]!);
			code = read(bytes, length);
		}
		if (code !== 0) return failure(code);
		if (!length[0] || length[0] > bytes.length) return { status: "failed" };
		let path: string;
		try {
			path = decoder.decode(bytes.subarray(0, length[0]));
		} catch {
			return { status: "failed" };
		}
		if (path.includes("\0") || !isAbsolute(path)) return { status: "failed" };
		return { status: "ok", path };
	};
}
