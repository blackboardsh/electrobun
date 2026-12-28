import { statuses } from "./coreStatus";
import { toCString } from "./ffiCString";

const methods = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"] as const;
export type NetworkRule = {
	/** Exact canonical origin only. No paths, credentials, wildcards or query strings. */
	origin: string;
	method?: typeof methods[number];
} & (
	| { action: "observe" | "block" }
	| { action: "setHeader"; name: "X-Electrobun-Client" | "X-Electrobun-Channel"; value: string }
);

export type SessionNetworkOptions = {
	/** Explicit HTTP proxy without authentication or bypass options. */
	proxy?: string;
	/** First matching rule wins. Header values must be non-secret application labels. */
	rules?: readonly NetworkRule[];
};
export type NetworkStatus = typeof statuses[number];
export type NetworkSnapshotResult =
	| { status: "ok"; matches: readonly (number | null)[] }
	| { status: Exclude<NetworkStatus, "ok"> };

interface NetworkAPI {
	electrobunConfigureSessionNetwork(partition: Uint8Array, json: Uint8Array): number;
	electrobunReadSessionNetwork(partition: Uint8Array, dst: Uint8Array, capacity: number, used: Uint32Array): number;
}

function validPartition(partition: string) {
	if (typeof partition !== "string") return false;
	const name = /^(?:persist:)?([a-z][a-z0-9_-]{0,47})$/.exec(partition)?.[1];
	return !!name && !["default", "system", "private"].includes(name);
}

function validEndpoint(text: string, proxy: boolean) {
	if (typeof text !== "string" || text.length > 280) return false;
	const match = /^(https?):\/\/([a-z0-9.-]+)(?::([1-9][0-9]{0,4}))?$/.exec(text);
	if (!match) return false;
	const host = match[2]!;
	if (host.length > 253 || host.split(".").some(label =>
		!label || label.length > 63 || label.startsWith("-") || label.endsWith("-"))) return false;
	try {
		const url = new URL(text);
		// URL parsing also rejects invalid ports and non-canonical numeric aliases.
		return url.hostname === host && (proxy ? match[1] === "http" && !!match[3] : url.origin === text);
	} catch {
		return false;
	}
}

function encode(options: SessionNetworkOptions) {
	if (!options || typeof options !== "object" || Array.isArray(options) ||
		Object.keys(options).some(key => key !== "rules" && key !== "proxy")) return;
	const { proxy, rules } = options;
	if (proxy !== undefined && !validEndpoint(proxy, true)) return;
	if (rules !== undefined && (!Array.isArray(rules) || rules.length > 64)) return;
	if (!proxy && !rules?.length) return;
	const clean: NetworkRule[] = [];
	for (const rule of rules ?? []) {
		if (!rule || typeof rule !== "object") return;
		const { action, method, origin } = rule;
		if (!validEndpoint(origin, false) || (method !== undefined && !methods.includes(method))) return;
		const fields = ["origin", "method", "action"];
		const base = method === undefined ? { origin } : { origin, method };
		if (action === "setHeader") {
			const { name, value } = rule;
			if (!origin.startsWith("https://") || (name !== "X-Electrobun-Client" && name !== "X-Electrobun-Channel") ||
				typeof value !== "string" || !/^[a-zA-Z0-9._-]{1,64}$/.test(value)) return;
			fields.push("name", "value");
			clean.push({ ...base, action, name, value });
		} else if (action === "observe" || action === "block") {
			clean.push({ ...base, action });
		} else return;
		if (Object.keys(rule).some(key => !fields.includes(key))) return;
	}
	const json = toCString(JSON.stringify({ proxy, rules: rules === undefined ? undefined : clean }));
	return json.length <= 32769 ? json : undefined;
}

export function createSessionNetwork(symbols: () => NetworkAPI | undefined) {
	return {
		/** Configure once before the partition's first use. Only native WebViews can use configured partitions. */
		configureNetwork(partition: string, options: SessionNetworkOptions): NetworkStatus {
			if (!validPartition(partition)) return "invalid_argument";
			const json = encode(options);
			if (!json) return "invalid_argument";
			const api = symbols();
			if (!api) return "unavailable";
			return statuses[api.electrobunConfigureSessionNetwork(toCString(partition), json)] ?? "failed";
		},
		/** Cumulative counts in rule order. A null entry means this engine cannot count matches. */
		readNetwork(partition: string): NetworkSnapshotResult {
			if (!validPartition(partition)) return { status: "invalid_argument" };
			const api = symbols();
			if (!api) return { status: "unavailable" };
			const bytes = new Uint8Array(2048);
			const used = new Uint32Array(1);
			const code = api.electrobunReadSessionNetwork(toCString(partition), bytes, bytes.length, used);
			const status = statuses[code] ?? "failed";
			if (status !== "ok") return { status };
			if (!used[0] || used[0] > bytes.length) return { status: "failed" };
			try {
				const { matches } = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes.subarray(0, used[0])));
				if (Array.isArray(matches) && matches.length <= 64 && matches.every(
					count => count === null || (Number.isSafeInteger(count) && count >= 0),
				)) return { status: "ok", matches };
			} catch {
				// A malformed snapshot must not expose arbitrary native fields.
			}
			return { status: "failed" };
		},
	};
}
