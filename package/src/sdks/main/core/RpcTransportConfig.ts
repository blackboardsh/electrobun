import { readFileSync } from "node:fs";
import { rpcTransportFromBuildConfig, type RpcTransport } from "../../../shared/rpcTransport";

/** Read separately from BuildConfig's permissive fallback: a malformed
 * configuration must not silently open a listener in a native-IPC app. */
export function readRpcTransport(path = "../Resources/build.json"): RpcTransport {
	let source: string;
	try {
		source = readFileSync(path, "utf8");
	} catch (error) {
		if ((error as NodeJS.ErrnoException).code === "ENOENT") return "websocket";
		throw error;
	}
	return rpcTransportFromBuildConfig(JSON.parse(source));
}
