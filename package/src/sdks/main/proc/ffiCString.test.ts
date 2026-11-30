import { describe, expect, it } from "bun:test";
import { CFunction, FFIType, JSCallback, dlopen } from "bun:ffi";
import { CStringCallbackResult, toCString } from "./ffiCString";

const libcPath = process.platform === "win32" ? "msvcrt.dll"
	: process.platform === "darwin" ? "libSystem.B.dylib" : "libc.so.6";

function collectTemporaryStrings(): void {
	// Match the short allocations used for renderers, URLs and profile names.
	// Recycling their storage exposes a pointer whose Buffer was already lost.
	for (let pass = 0; pass < 2; pass++) {
		const churn = Array.from({ length: 15_000 }, () => Buffer.from("x".repeat(127) + "\0"));
		Bun.gc(true);
		expect(churn[0]!.byteLength).toBe(128);
	}
}

function openComparison() {
	return dlopen(libcPath, {
		memcmp: { args: [FFIType.cstring, FFIType.cstring, FFIType.u64], returns: FFIType.i32 },
	});
}

describe("FFI string ownership", () => {
	it("encodes UTF-8 and preserves the requested terminator", () => {
		expect([...toCString("")]).toEqual([0]);
		expect([...toCString("\u00e9")]).toEqual([0xc3, 0xa9, 0]);
		expect([...toCString("cef\0")]).toEqual([99, 101, 102, 0]);
		expect([...toCString("cef", false)]).toEqual([99, 101, 102]);
	});

	it("keeps earlier FFI string arguments alive while later arguments collect garbage", () => {
		const library = openComparison();
		try {
			for (let iteration = 0; iteration < 8; iteration++) {
				const source = `cef|persist:profile-${iteration}|views://main/\u00e9.html|`.repeat(4).slice(0, 127);
				const expected = new TextEncoder().encode(`${source}\0`);
				const laterArgument = () => {
					collectTemporaryStrings();
					return expected;
				};
				// No local variable retains the first allocation. Its ownership must
				// travel with the argument, including across the GC in the next one.
				expect(library.symbols.memcmp(toCString(source), laterArgument(), BigInt(expected.length))).toBe(0);
			}
		} finally {
			library.close();
		}
	});

	it("retains callback results until replacement independently for each callback", () => {
		const library = openComparison();
		const mime = new CStringCallbackResult();
		const html = new CStringCallbackResult();
		let mimeValue = "text/html";
		let htmlValue = "<html>initial</html>";
		const mimeCallback = new JSCallback(() => mime.toPointer(mimeValue), { args: [], returns: FFIType.cstring });
		const htmlCallback = new JSCallback(() => html.toPointer(htmlValue), { args: [], returns: FFIType.cstring });
		const callMime = CFunction({ ptr: mimeCallback.ptr!, args: [], returns: FFIType.ptr });
		const callHtml = CFunction({ ptr: htmlCallback.ptr!, args: [], returns: FFIType.ptr });
		try {
			const firstMime = callMime();
			const firstHtml = callHtml();
			collectTemporaryStrings();
			expect(library.symbols.memcmp(firstMime, toCString(mimeValue), BigInt(Buffer.byteLength(mimeValue) + 1))).toBe(0);
			expect(library.symbols.memcmp(firstHtml, toCString(htmlValue), BigInt(Buffer.byteLength(htmlValue) + 1))).toBe(0);

			mimeValue = "application/json";
			const nextMime = callMime();
			collectTemporaryStrings();
			expect(library.symbols.memcmp(nextMime, toCString(mimeValue), BigInt(Buffer.byteLength(mimeValue) + 1))).toBe(0);
			// Replacing the MIME result must not release the other callback's HTML.
			expect(library.symbols.memcmp(firstHtml, toCString(htmlValue), BigInt(Buffer.byteLength(htmlValue) + 1))).toBe(0);

			htmlValue = "";
			const emptyHtml = callHtml();
			collectTemporaryStrings();
			expect(library.symbols.memcmp(emptyHtml, toCString(""), 1n)).toBe(0);
		} finally {
			mimeCallback.close();
			htmlCallback.close();
			callMime.close();
			callHtml.close();
			library.close();
		}
	});
});
