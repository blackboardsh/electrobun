import { expect, test } from "bun:test";
import { resolveRpcTransport, rpcTransportFromBuildConfig } from "./rpcTransport";

test("RPC transport preserves the default and honors explicit native IPC", () => {
	expect(resolveRpcTransport(undefined)).toBe("websocket");
	expect(resolveRpcTransport("websocket")).toBe("websocket");
	expect(resolveRpcTransport("native")).toBe("native");
});

test("build configuration validates transport without weakening malformed settings", () => {
	expect(rpcTransportFromBuildConfig({})).toBe("websocket");
	expect(rpcTransportFromBuildConfig({ runtime: { rpcTransport: "native" } })).toBe("native");
	for (const value of [null, [], { runtime: null }, { runtime: [] }, { runtime: { rpcTransport: null } }]) {
		expect(() => rpcTransportFromBuildConfig(value)).toThrow();
	}
});

test("invalid transport settings do not silently enable a TCP listener", () => {
	for (const value of [null, false, 0, "", "Native", "ws", {}]) {
		expect(() => resolveRpcTransport(value)).toThrow("runtime.rpcTransport");
	}
});
