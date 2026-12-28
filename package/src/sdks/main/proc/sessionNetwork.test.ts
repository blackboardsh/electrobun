import { expect, test } from "bun:test";
import { createSessionNetwork, type SessionNetworkOptions } from "./sessionNetwork";

const partition = "persist:work_2";
const options: SessionNetworkOptions = {
	proxy: "http://proxy.invalid:8888",
	rules: [
		{ origin: "https://app.invalid", method: "GET", action: "observe" },
		{ origin: "http://example.invalid:8080", action: "block" },
		{ origin: "https://app.invalid", action: "setHeader", name: "X-Electrobun-Client", value: "desktop" },
	],
};

function fixture() {
	const installed = new Map<string, unknown>();
	const state = { status: 0, json: '{"matches":[2,null,0]}' };
	const decode = (data: Uint8Array) => new TextDecoder().decode(data.subarray(0, -1));
	const session = createSessionNetwork(() => ({
		electrobunConfigureSessionNetwork(key, bytes) {
			if (state.status) return state.status;
			const id = decode(key);
			if (installed.has(id)) return 2;
			installed.set(id, JSON.parse(decode(bytes)));
			return 0;
		},
		electrobunReadSessionNetwork(_key, bytes, capacity, used) {
			const data = new TextEncoder().encode(state.json);
			used[0] = data.length;
			if (capacity >= data.length) bytes.set(data);
			return state.status;
		},
	}));
	return { installed, state, ...session };
}

test("ordered network rules are immutable per partition and unsupported combinations are atomic", () => {
	const session = fixture();
	expect(session.configureNetwork(partition, options)).toBe("ok");
	expect(session.configureNetwork(partition, { rules: [] })).toBe("invalid_argument");
	expect(session.configureNetwork(partition, { proxy: "http://proxy.invalid:80" })).toBe("denied");
	expect(session.installed.get(partition)).toEqual(options);
	expect(session.configureNetwork("work_2", { rules: [options.rules![0]!] })).toBe("ok");
	expect(session.installed.get("work_2")).toEqual({ rules: [options.rules![0]] });
	session.state.status = 1;
	expect(session.configureNetwork("unsupported", options)).toBe("unavailable");
	expect(session.installed.has("unsupported")).toBe(false);
});

test("partition aliases, unsupported origins and arbitrary header options never reach the backend", () => {
	const session = fixture();
	for (const name of ["", "default", "system", "private", "Upper", "a\0x", "1", "x".repeat(49), "other:alias"]) {
		for (const key of [name, "persist:" + name]) {
			expect(session.configureNetwork(key, options)).toBe("invalid_argument");
			expect(session.readNetwork(key)).toEqual({ status: "invalid_argument" });
		}
	}
	const rule = options.rules![2]!;
	for (const bad of [
		{}, { proxy: "https://example.invalid:443" }, { proxy: "http://host.invalid" },
		{ proxy: "http://host.invalid:65536" }, { proxy: "http://host.invalid:80/" },
		{ ...options, bypass: [] }, { rules: Array(65).fill(rule) },
		...[{ name: "X-Unknown" }, { method: "get" }, { origin: "http://host.invalid" }, { origin: "https://*.invalid" },
			{ origin: "https://x.invalid:443" }, { origin: "https://x.invalid/path" }, { value: "a\nb" },
			{ value: "x".repeat(65) }, { value: "a b" }, { action: "something" }, { action: "block" },
		].map(fields => ({ rules: [{ ...rule, ...fields }] })),
	]) expect(session.configureNetwork(partition, bad as SessionNetworkOptions)).toBe("invalid_argument");
	expect(session.installed.size).toBe(0);
});

test("snapshot returns nullable counts only and rejects malformed records", () => {
	const session = fixture();
	expect(session.readNetwork(partition)).toEqual({ status: "ok", matches: [2, null, 0] });
	for (const row of ["bad", "[]", "x".repeat(2049), '{"matches":[false]}', '{"matches":[-1]}',
		'{"matches":[9007199254740992]}', JSON.stringify({ matches: Array(65).fill(0) })]) {
		session.state.json = row;
		expect(session.readNetwork(partition)).toEqual({ status: "failed" });
	}
	session.state.status = 8;
	expect(session.readNetwork(partition)).toEqual({ status: "would_block" });
	const unsupported = createSessionNetwork(() => undefined);
	expect(unsupported.configureNetwork(partition, options)).toBe("unavailable");
	expect(unsupported.readNetwork(partition)).toEqual({ status: "unavailable" });
});
