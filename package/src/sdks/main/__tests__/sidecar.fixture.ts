import assert from "node:assert/strict";
import { mock } from "bun:test";
import { toArrayBuffer, type Pointer } from "bun:ffi";

const { forceExitWithSidecars } = await import("../proc/sidecarExit");
const scenario = process.argv[2];
const handle = (1n << 60n) + 3n;
const requests: unknown[] = [];
const calls: string[] = [];
const sent: number[] = [];
let status = 0;

function count(address: Pointer, value: number) {
	new Uint32Array(toArrayBuffer(address, 0, 4))[0] = value;
}

function called(op: string, id: bigint) {
	assert.equal(id, handle);
	calls.push(op);
	return status;
}

if (scenario === "restricted") {
	mock.module("../proc/native", () => ({
		trustedCorePath: () => undefined,
		ffi: { request: new Proxy({}, { get: () => assert.fail("dispatched through bridge") }) },
	}));
} else {
	mock.module("../proc/sidecarNative", () => ({
		sidecarSymbols: () => ({
			forceExit(code: number) { calls.push(`exit:${code}`); },
			electrobunSidecarStart(bytes: Pointer, length: number, out: Pointer) {
				const json = new TextDecoder().decode(toArrayBuffer(bytes, 0, length));
				requests.push(JSON.parse(json));
				new BigUint64Array(toArrayBuffer(out, 0, 8))[0] = handle;
				return status;
			},
			electrobunSidecarWrite(id: bigint, source: Pointer, len: number, used: Pointer) {
				if (!status) {
					const n = Math.min(2, len);
					sent.push(...new Uint8Array(toArrayBuffer(source, 0, n)));
					count(used, n);
				}
				return called("write", id);
			},
			electrobunSidecarRead(id: bigint, output: number, dst: Pointer, len: number, used: Pointer) {
				if (!status) {
					new Uint8Array(toArrayBuffer(dst, 0, len))[0] = output;
					count(used, 1);
				}
				return called("read", id);
			},
			electrobunSidecarWait(id: bigint, timeout: number, kind: Pointer, code: Pointer) {
				count(kind, 1);
				count(code, 17);
				return called(`wait:${timeout}`, id);
			},
			electrobunSidecarCloseInput: (id: bigint) => called("close", id),
			electrobunSidecarCancel: (id: bigint) => called("cancel", id),
			electrobunSidecarRelease: (id: bigint) => called("release", id),
		}),
	}));
}

const { Sidecar, SidecarError } = await import("../core/Sidecar");
function fails(expected: string, run: () => unknown) {
	assert.throws(run, (e: unknown) => e instanceof SidecarError && e.status === expected && !e.message.includes("private"));
}

switch (scenario) {
	case "fatal": {
		forceExitWithSidecars();
		status = 1;
		fails("unavailable", () => Sidecar.start("reader"));
		forceExitWithSidecars();
		assert.deepEqual(calls, []);
		status = 0;
		Sidecar.start("reader");
		forceExitWithSidecars();
		assert.deepEqual(calls, ["exit:1"]);
		break;
	}
	case "restricted":
		fails("unavailable", () => Sidecar.start("reader"));
		break;
	case "launch": {
		fails("invalid_argument", () => Sidecar.start("../reader"));
		fails("invalid_argument", () => Sidecar.start("reader", { args: ["bad\0arg"] }));
		fails("invalid_argument", () => Sidecar.start("reader", { args: ["🐇".repeat(16384)] }));
		fails("invalid_argument", () => Sidecar.start("reader", { args: Array(1025).fill("a") }));
		fails("invalid_argument", () => Sidecar.start("reader", { env: { MODE: "bad\0mode" } }));
		assert.equal(requests.length, 0);
		const options = { args: ["a b", "$literal", "🐇"], env: { LANG: "private" } };
		status = 2;
		fails("denied", () => Sidecar.start("reader", options));
		assert.deepEqual(requests, [{ name: "reader", ...options }]);
		status = 100;
		fails("failed", () => Sidecar.start("reader"));
		break;
	}
	case "streams": {
		const child = Sidecar.start("reader");
		const buffer = new Uint8Array([1, 0, 7]);
		assert.equal(child.write(buffer), 2);
		status = 8;
		assert.equal(child.write(buffer.subarray(2)), null);
		assert.equal(child.read("stderr", buffer), null);
		assert.deepEqual(calls, ["write", "write", "read"]);
		status = 0;
		assert.equal(child.write(buffer.subarray(2)), 1);
		assert.deepEqual(sent, [1, 0, 7]);
		child.closeInput();
		assert.equal(child.read("stdout", buffer), 1);
		assert.equal(child.read("stderr", buffer.subarray(1)), 1);
		assert.deepEqual([...buffer], [1, 2, 7]);
		status = 9;
		assert.equal(child.read("stdout", buffer), 0);
		fails("closed", () => child.write(buffer));
		fails("invalid_argument", () => child.read("stdout", new Uint8Array()));
		status = 0;
		child.release();
		break;
	}
	case "lifecycle": {
		const child = Sidecar.start("reader");
		fails("invalid_argument", () => child.wait(0x100000000));
		status = 8;
		assert.equal(child.wait(), null);
		status = 0;
		child.cancel();
		status = 3;
		fails("cancelled", () => child.read("stdout", new Uint8Array(1)));
		status = 0;
		assert.deepEqual(child.wait(50), { kind: "exited", code: 17 });
		child.release();
		child.release();
		fails("invalid_handle", () => child.cancel());
		assert.deepEqual(calls, ["wait:0", "cancel", "read", "wait:50", "release"]);
		break;
	}
	default: assert.fail("Unknown scenario");
}
