// Package as the Bun or Cottontail entrypoint. Stage src/core/sidecar_fixture.zig
// as "reader" with launch.allowArgs and launch.env = ["READER_MODE"].
import { Sidecar, SidecarError, Utils, type SidecarExit } from "../index";

function check(value: unknown, operation: string) {
	if (!value) throw new Error(`Sidecar fixture failed during ${operation}`);
}

async function run() {
	for (const [name, env] of [["undeclared", {}], ["reader", { UNLISTED: "deny" }]] as const) {
		let denied = false;
		try {
			Sidecar.start(name, { env }).release();
		} catch (error) {
			denied = error instanceof SidecarError && error.status === "denied";
		}
		check(denied, "launch policy");
	}

	const child = Sidecar.start("reader", { args: ["local 🐇"], env: { READER_MODE: "-ok" } });
	let other: Sidecar | undefined;
	try {
		other = Sidecar.start("reader", { args: ["linger"] });
		check(other.wait() === null, "nonblocking wait");
		const input = Uint8Array.from({ length: 262151 }, (_, i) => i % 256);
		const buffer = new Uint8Array(16384);
		const stderr: number[] = [];
		let written = 0, read = 0;
		let stdoutOpen = true, stderrOpen = true, partial = false;
		let exit: SidecarExit | null = null;
		const deadline = Date.now() + 10000;
		while (stdoutOpen || stderrOpen || !exit) {
			check(Date.now() < deadline, "drain timeout");
			if (written < input.length) {
				const n = child.write(input.subarray(written));
				if (n !== null) {
					partial ||= n < input.length - written;
					written += n;
					if (written === input.length) child.closeInput();
				}
			}
			if (stdoutOpen) {
				const n = child.read("stdout", buffer);
				if (n === 0) stdoutOpen = false;
				else if (n !== null) {
					for (let i = 0; i < n; i++) check(buffer[i] === input[read + i], "binary echo");
					read += n;
				}
			}
			if (stderrOpen) {
				const n = child.read("stderr", buffer);
				if (n === 0) stderrOpen = false;
				else if (n !== null) stderr.push(...buffer.subarray(0, n));
			}
			exit ??= child.wait();
			if (stdoutOpen || stderrOpen || !exit) await new Promise(resolve => setTimeout(resolve, 5));
		}
		check(read === input.length && partial, "partial writes");
		check(exit.kind === "exited" && exit.code === 17, "exit code");
		check(new TextDecoder().decode(new Uint8Array(stderr)) === "local 🐇-ok", "stderr");
		other.cancel();
		check(other.wait(2000) !== null, "cancel");
		console.log(`PASS sidecar echo and cancellation (${read} bytes)`);
	} finally {
		try { child.release(); }
		finally { other?.release(); }
	}
}

run().then(() => Utils.quit(0), error => {
	console.error(error);
	Utils.quit(1);
});
