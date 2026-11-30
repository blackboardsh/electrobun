import { CString, ptr, type Pointer } from "bun:ffi";

const utf8Encoder = new TextEncoder();

/** Pass the buffer itself to FFI so its bytes stay alive while later arguments
 * are evaluated and until the native call returns. A bare ptr(buffer) does not
 * retain the allocation. Native code must copy strings it keeps after return. */
export function toCString(value: string, addNullTerminator = true): Uint8Array<ArrayBuffer> {
	return utf8Encoder.encode(addNullTerminator && !value.endsWith("\0") ? `${value}\0` : value);
}

/** Callback returns cross the ABI as a bare pointer, so keep one buffer per
 * callback. The borrowed pointer remains valid until the next call of that
 * callback; native callers must copy it before then. Never share this slot
 * between callbacks or use it for ordinary FFI arguments. */
export class CStringCallbackResult {
	private bytes = toCString("");

	toPointer(value: string): Pointer {
		this.bytes = toCString(value);
		return ptr(this.bytes);
	}
}

/**
 * Bun 1.4 decodes `FFIType.cstring` callback arguments to JavaScript strings.
 * Cottontail and earlier Bun releases expose the same arguments as pointers.
 */
export type FFICStringCallbackValue = string | Pointer | null;

export function ffiCStringToString(value: FFICStringCallbackValue): string {
	if (typeof value === "string") return value;
	return value ? new CString(value).toString() : "";
}
