import { dlopen, FFIType } from "bun:ffi";
import { trustedCorePath } from "./native";

function open(path: string) {
	const { ptr, u32, u64 } = FFIType;
	return dlopen(path, {
		forceExit: { args: [FFIType.i32], returns: FFIType.void },
		electrobunSidecarStart: { args: [ptr, u32, ptr], returns: u32 },
		electrobunSidecarRead: { args: [u64, u32, ptr, u32, ptr], returns: u32 },
		electrobunSidecarWrite: { args: [u64, ptr, u32, ptr], returns: u32 },
		electrobunSidecarCloseInput: { args: [u64], returns: u32 },
		electrobunSidecarWait: { args: [u64, u32, ptr, ptr], returns: u32 },
		electrobunSidecarCancel: { args: [u64], returns: u32 },
		electrobunSidecarRelease: { args: [u64], returns: u32 },
	});
}

let library: ReturnType<typeof open> | null | undefined;

// Keep the library alive for the worker's lifetime. Missing exports on an
// older Core only disable sidecars, never the rest of the SDK.
export function sidecarSymbols() {
	if (library === undefined) {
		const path = trustedCorePath();
		try {
			library = path ? open(path) : null;
		} catch {
			library = null;
		}
	}
	return library?.symbols;
}
