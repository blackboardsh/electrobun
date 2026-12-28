import { expect, test } from "bun:test";
import { encodeSidecarFrame, SidecarFrameDecoder, SidecarRPC, type SidecarFrame } from "./SidecarProtocol";
import vectors from "../../zig/sidecar-protocol-v1.json";

for (const vector of vectors) {
	test("EB v1 wire compatibility: " + vector.name, () => {
		const bytes = Uint8Array.from(Buffer.from(vector.hex, "hex"));
		const decoder = new SidecarFrameDecoder();
		const frames: SidecarFrame[] = [];
		const consume = () => {
			for (const byte of bytes) decoder.push(Uint8Array.of(byte), frame => frames.push(frame));
			decoder.finish();
		};
		if (!vector.valid) {
			expect(consume).toThrow("Invalid EB");
			expect(frames).toHaveLength(0);
			expect(() => decoder.push(bytes, () => {})).toThrow();
			return;
		}
		consume();
		expect(frames).toHaveLength(1);
		expect(frames[0]).toMatchObject({ kind: vector.kind, id: vector.id });
		expect(encodeSidecarFrame(frames[0]!)).toEqual(bytes);
	});
}

test("arbitrary chunks, including zero-length data and packets larger than a pipe", () => {
	const raw = Uint8Array.from({ length: 1024 * 1024 }, (_, i) => i % 256);
	const frames: SidecarFrame[] = [
		{ kind: 4, id: 1 },
		{ kind: 0, id: 0, data: raw },
		{ kind: 0, id: 0, data: new Uint8Array(0) },
		{ kind: 1, id: 9, method: "🐇", params: { quoted: '"[\\"' + "[".repeat(80) } },
	];
	const wire = Buffer.concat(frames.map(f => new Uint8Array(encodeSidecarFrame(f))));
	const stream = new SidecarFrameDecoder();
	const seen: SidecarFrame[] = [];
	for (let i = 0; i < wire.length; i += 8191) {
		stream.push(new Uint8Array(wire.subarray(i, i + 8191)), frame => seen.push(frame));
	}
	stream.finish();
	wire.fill(0);
	expect(seen).toEqual(frames);
});

test("truncation, invalid params, NUL in method and overlong UTF-8", () => {
	const decoder = new SidecarFrameDecoder();
	decoder.push(encodeSidecarFrame({ kind: 2, id: 42, result: true }).subarray(0, 14), () => {});
	expect(() => decoder.finish()).toThrow();
	for (const frame of [
		{ kind: 1, id: 1, method: "x", params: undefined },
		{ kind: 1, id: 1, method: "a\0b", params: {} },
		{ kind: 1, id: 1, method: "🐇".repeat(33), params: {} },
		{ kind: 2, id: 0, result: true },
		{ kind: 2, id: 3, result: NaN },
		{ kind: 2, id: 3, result: "🐇".repeat(262144) },
		{ kind: 0, id: 0, data: new Uint8Array(1024 * 1024 + 1) },
	] satisfies SidecarFrame[]) expect(() => encodeSidecarFrame(frame)).toThrow();
});

type Methods = { log: { params: string; result: number } };
const pause = () => new Promise(resolve => setTimeout(resolve, 8));

test("RPC handles backpressure, reordered replies, binary events and error details", async () => {
	const replies: Uint8Array[] = [];
	const seen: SidecarFrame[] = [];
	const decoder = new SidecarFrameDecoder();
	const diagnostics: number[] = [], data: number[] = [];
	let blocked = true;
	const rpc = new SidecarRPC<Methods>({
		write(chunk) {
			if (blocked) return null;
			const n = Math.min(7, chunk.length);
			decoder.push(chunk.subarray(0, n), frame => {
				seen.push(frame);
				if (seen.length === 2) {
					replies.push(encodeSidecarFrame({ kind: 2, id: 2, result: 22 }),
						encodeSidecarFrame({ kind: 0, id: 0, data: Uint8Array.of(255) }),
						encodeSidecarFrame({ kind: 3, id: 1, code: "BAD", message: "oops" }));
				}
			});
			return n;
		},
		read(stream, output) {
			if (stream === "stderr") {
				if (!blocked) return 0;
				output[0] = 9;
				blocked = false;
				return 1;
			}
			const reply = replies.shift();
			if (!reply) return null;
			output.set(reply);
			return reply.length;
		},
	}, { onStderr: b => diagnostics.push(...b), onBytes: b => data.push(...b) });
	const first = rpc.request("log", "first");
	const second = rpc.request("log", "second");
	await expect(first).rejects.toMatchObject({ code: "BAD", message: "oops" });
	expect(await second).toBe(22);
	expect(diagnostics).toEqual([9]);
	expect(data).toEqual([255]);
	expect(seen.map(f => f.id)).toEqual([1, 2]);
	rpc.close();
});

test("abort keeps a partial frame intact, cancels sent work and does no idle I/O", async () => {
	const abort = new AbortController();
	const seen: SidecarFrame[] = [];
	const decoder = new SidecarFrameDecoder();
	let reads = 0, writes = 0;
	const rpc = new SidecarRPC<Methods>({
		write(bytes) {
			const n = writes++ === 0 ? 3 : bytes.length;
			decoder.push(bytes.subarray(0, n), frame => seen.push(frame));
			return n;
		},
		read() {
			reads++;
			if (writes === 1) abort.abort();
			return null;
		},
	});
	await expect(rpc.request("log", "x", { signal: abort.signal })).rejects.toMatchObject({ code: "cancelled" });
	await pause();
	expect(seen.map(f => [f.kind, f.id])).toEqual([[1, 1], [4, 1]]);
	const idle = reads;
	await pause();
	expect(reads).toBe(idle);
	rpc.close();
});

test("RPC enforces byte and pending limits, releases rejected calls and reports disconnect", async () => {
	let eof = false;
	const rpc = new SidecarRPC<Methods>({
		write: () => null,
		read: () => eof ? 0 : null,
	});
	const pending = rpc.request("log", "a".repeat(600000), { timeoutMs: 25 });
	await expect(rpc.request("log", "b".repeat(600000))).rejects.toMatchObject({ code: "would_block" });
	await expect(pending).rejects.toMatchObject({ code: "timeout" });
	const all = Promise.allSettled(Array.from({ length: 32 }, () => rpc.request("log", "x")));
	await expect(rpc.request("log", "overflow")).rejects.toMatchObject({ code: "would_block" });
	eof = true;
	expect((await all).every(r => r.status === "rejected" && r.reason.code === "closed")).toBe(true);
	await expect(rpc.request("log", "closed")).rejects.toMatchObject({ code: "closed" });
	rpc.close();
});

test("cancellation gets the next frame boundary and its own write budget", async () => {
	const abort = new AbortController();
	const decoder = new SidecarFrameDecoder();
	const seen: [number, number][] = [];
	const replies: Uint8Array[] = [];
	const now = Date.now;
	let clock = now();
	let partial = false, blocked = false;
	const rpc = new SidecarRPC<Methods>({
		write(chunk) {
			if (blocked) return null;
			// Start B but leave A's request in flight.
			const n = seen.length === 1 && !partial ? 3 : chunk.length;
			if (n === 3) partial = blocked = true;
			decoder.push(chunk.subarray(0, n), frame => {
				seen.push([frame.kind, frame.id]);
				if (frame.kind === 1 && frame.id !== 1) {
					replies.push(encodeSidecarFrame({ kind: 2, id: frame.id, result: frame.id }));
				}
			});
			return n;
		},
		read(stream, output) {
			if (stream === "stderr") return 0;
			if (blocked) abort.abort();
			// Delay both replies until the helper receives C.
			if (!seen.some(([, id]) => id === 3)) return null;
			const reply = replies.shift();
			if (!reply) return null;
			output.set(reply);
			return reply.length;
		},
	});
	try {
		Date.now = () => clock;
		const first = rpc.request("log", "A", { signal: abort.signal });
		const rest = Promise.allSettled([rpc.request("log", "B"), rpc.request("log", "C")]);
		await expect(first).rejects.toMatchObject({ code: "cancelled" });
		clock += 1100;
		blocked = false;
		expect(await rest).toEqual([
			{ status: "fulfilled", value: 2 }, { status: "fulfilled", value: 3 },
		]);
		expect(seen).toEqual([[1, 1], [1, 2], [4, 1], [1, 3]]);
		decoder.finish();
	} finally {
		Date.now = now;
		rpc.close();
	}
});

test("a cancellation stalled at the head still times out", async () => {
	const abort = new AbortController();
	const now = Date.now;
	let clock = now(), sent = false;
	const rpc = new SidecarRPC<Methods>({
		write(chunk) {
			if (sent) {
				clock += 1100;
				return null;
			}
			sent = true;
			return chunk.length;
		},
		read() {
			if (sent) abort.abort();
			return null;
		},
	});
	try {
		Date.now = () => clock;
		const first = rpc.request("log", "A", { signal: abort.signal });
		const next = rpc.request("log", "B");
		await expect(first).rejects.toMatchObject({ code: "cancelled" });
		await expect(next).rejects.toMatchObject({ code: "timeout", message: "Sidecar write stalled" });
	} finally {
		Date.now = now;
		rpc.close();
	}
});
