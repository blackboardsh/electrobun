// From package/, build the reader and declare build.sidecars.reader = { binary: "reader" }.
// zig build-exe -OReleaseSmall --dep rpc -Mroot=src/sdks/main/__tests__/sidecar-rpc-echo.zig -Mrpc=src/sdks/zig/sidecar_rpc.zig -femit-bin=reader
// Package this entrypoint with each of Bun and Cottontail and run the launcher.
import { Sidecar, SidecarFrameDecoder, SidecarRPC, SidecarRPCError, Utils, encodeSidecarFrame } from "../index";

type Echo = { params: { text: string }; result: { text: string } };
type Methods = {
	echo: Echo;
	noisy: Echo;
	unknown: { params: null; result: never };
	wait: { params: null; result: never };
};

async function binaryEcho(child: Sidecar) {
	const decoder = new SidecarFrameDecoder();
	const data = Uint8Array.from({ length: 262151 }, (_, i) => i & 255);
	const packet = encodeSidecarFrame({ kind: 0, id: 0, data });
	const buffer = new Uint8Array(16384);
	const deadline = Date.now() + 10000;
	let sent = 0, received = false;
	while (!received) {
		if (Date.now() >= deadline) throw new Error("No binary reply");
		if (sent < packet.length) sent += child.write(packet.subarray(sent)) ?? 0;
		if (child.read("stderr", buffer)) throw new Error("Unexpected diagnostic");
		const n = child.read("stdout", buffer);
		if (n === 0) throw new Error("Premature EOF");
		if (n !== null) decoder.push(buffer.subarray(0, n), frame => {
			if (frame.kind !== 0 || frame.data.length !== data.length || frame.data.some((v, i) => v !== data[i])) {
				throw new Error("Invalid binary reply");
			}
			received = true;
		});
		if (!received) await new Promise(resolve => setTimeout(resolve, 1));
	}
	decoder.finish();
}

async function run() {
	const child = Sidecar.start("reader");
	try {
		await binaryEcho(child);
		let diagnostics = 0;
		const rpc = new SidecarRPC<Methods>(child, {
			onStderr: bytes => { diagnostics += bytes.length; },
		});
		try {
			const text = "🐇".repeat(50000);
			const [large, small] = await Promise.all([
				rpc.request("noisy", { text }),
				rpc.request("echo", { text: "second" }),
			]);
			if (large.text !== text || small.text !== "second") throw new Error("Wrong RPC result");
			for (const [method, code] of [["unknown", "BAD"], ["wait", "timeout"]] as const) {
				try {
					await rpc.request(method, null, { timeoutMs: method === "wait" ? 40 : 10000 });
					throw new Error("Expected RPC rejection");
				} catch (error) {
					if (!(error instanceof SidecarRPCError) || error.code !== code) throw error;
				}
			}
			const after = await rpc.request("echo", { text: "after timeout" });
			if (after.text !== "after timeout" || diagnostics !== 131072) throw new Error("Invalid RPC recovery");
		} finally {
			rpc.close();
		}
		child.closeInput();
		const exit = child.wait(2000);
		if (exit?.kind !== "exited" || exit.code !== 0) throw new Error("Invalid helper exit");
		console.log("PASS framed sidecar binary, RPC, stderr, cancellation and recovery");
	} finally {
		child.release();
	}
}

run().then(() => Utils.quit(0), error => {
	console.error(error);
	Utils.quit(1);
});
