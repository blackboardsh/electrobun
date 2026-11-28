import { afterAll, expect, test } from "bun:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { readRpcTransport } from "./RpcTransportConfig";

const directory = mkdtempSync(join(tmpdir(), "electrobun-rpc-config-"));
afterAll(() => rmSync(directory, { recursive: true, force: true }));

test("native transport survives packaged config loading and a missing file keeps the legacy default", () => {
	expect(readRpcTransport(join(directory, "missing.json"))).toBe("websocket");
	const path = join(directory, "build.json");
	writeFileSync(path, JSON.stringify({ runtime: { rpcTransport: "native" } }));
	expect(readRpcTransport(path)).toBe("native");
	writeFileSync(path, JSON.stringify({ runtime: { rpcTransport: "websocket" } }));
	expect(readRpcTransport(path)).toBe("websocket");
});

test("broken or unreadable build metadata fails rather than falling back to a TCP listener", () => {
	const path = join(directory, "broken.json");
	for (const source of ["{", "null", '{"runtime":null}', '{"runtime":{"rpcTransport":"Native"}}']) {
		writeFileSync(path, source);
		expect(() => readRpcTransport(path)).toThrow();
	}
	expect(() => readRpcTransport(directory)).toThrow();
});
