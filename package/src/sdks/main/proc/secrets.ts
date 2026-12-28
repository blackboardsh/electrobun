/** Status for the desktop secret service. No native error text is exposed. */
export type SecretStatus = "ok" | "unavailable" | "denied" | "cancelled" | "failed" |
	"invalid_argument" | "would_block" | "not_found" | "locked";

export type SecretResult =
	| { status: "ok"; value: Uint8Array }
	| { status: Exclude<SecretStatus, "ok"> };

type SecretCall = (
	op: number, key: Uint8Array, keyLength: number,
	data: Uint8Array | null, dataLength: number, used: Uint32Array,
) => number;

const GET = 1, SET = 2, DELETE = 3;
const MAX_KEY = 256, MAX_VALUE = 2048;

// This service extends the common status space. Do not interpret unknown
// results (including errors from unrelated services) as success.
function failure(op: number, code: number): Exclude<SecretStatus, "ok"> {
	switch (code) {
		case 1: return "unavailable";
		case 2: return "denied";
		case 3: return "cancelled";
		case 5: return "invalid_argument";
		case 8: return "would_block";
		case 10: return op === SET ? "failed" : "not_found";
		case 11: return "locked";
		default: return "failed";
	}
}

export function createSecrets(resolve: () => SecretCall | undefined) {
	function run(op: typeof GET, key: string): SecretResult;
	function run(op: typeof SET, key: string, input: Uint8Array): SecretStatus;
	function run(op: typeof DELETE, key: string): SecretStatus;
	function run(op: number, key: string, input?: Uint8Array): SecretResult | SecretStatus {
		const error = (status: Exclude<SecretStatus, "ok">) => op === GET ? { status } : status;
		let encoded: Uint8Array | undefined;
		let data: Uint8Array | null = null;
		const used = new Uint32Array(1);
		try {
			if (typeof key !== "string" || !key.length || key.length > MAX_KEY ||
				/[\0\uD800-\uDFFF]/u.test(key)) return error("invalid_argument");
			if (op === SET && (!(input instanceof Uint8Array) ||
				!input.length || input.length > MAX_VALUE)) return error("invalid_argument");
			encoded = new TextEncoder().encode(key);
			if (encoded.length > MAX_KEY) return error("invalid_argument");
			const call = resolve();
			if (!call) return error("unavailable");

			// Use a private allocation even for set. Never mutate caller memory
			// or retain references to it across the synchronous native call.
			if (op === GET) data = new Uint8Array(MAX_VALUE);
			if (op === SET) data = new Uint8Array(input!);
			const code = call(op, encoded, encoded.length, data, data?.length ?? 0, used);
			if (code !== 0) return error(failure(op, code));
			if (op !== GET) return used[0] === 0 ? "ok" : "failed";
			const count = used[0]!;
			if (!count || count > MAX_VALUE) return error("failed");
			return { status: "ok", value: data!.slice(0, count) };
		} catch {
			return error("failed");
		} finally {
			data?.fill(0);
			encoded?.fill(0);
			used.fill(0);
		}
	}

	return Object.freeze({
		/**
		 * Read a binary value synchronously on a trusted desktop worker.
		 * The returned bytes are caller-owned. Wipe them with value.fill(0) after use.
		 */
		get: (key: string): SecretResult => run(GET, key),
		/**
		 * Store 1–2048 bytes under a 1–256 byte UTF-8 key. Worker-only.
		 * The caller retains ownership and should wipe the input after use.
		 */
		set: (key: string, value: Uint8Array): SecretStatus => run(SET, key, value),
		/** Delete a value in this packaged app and channel. Worker-only. */
		delete: (key: string): SecretStatus => run(DELETE, key),
	});
}
