export type RpcTransport = "websocket" | "native";

/** Invalid explicit values must fail rather than silently open a listener. */
export function resolveRpcTransport(value: unknown): RpcTransport {
	if (value === undefined || value === "websocket") return "websocket";
	if (value === "native") return "native";
	throw new TypeError('runtime.rpcTransport must be "websocket" or "native"');
}

export function rpcTransportFromBuildConfig(config: unknown): RpcTransport {
	if (typeof config !== "object" || config === null || Array.isArray(config)) {
		throw new TypeError("build.json must contain an object");
	}
	const runtime = (config as { runtime?: unknown }).runtime;
	if (runtime === undefined) return "websocket";
	if (typeof runtime !== "object" || runtime === null || Array.isArray(runtime)) {
		throw new TypeError("runtime must be an object");
	}
	return resolveRpcTransport((runtime as { rpcTransport?: unknown }).rpcTransport);
}
