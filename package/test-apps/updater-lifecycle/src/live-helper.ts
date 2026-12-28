import type Electrobun from "electrobun/bun";
import type { Sidecar } from "electrobun/bun";

// A fresh challenge after the veto distinguishes a still-live worker from
// bytes left in an old pipe. The release and PID come from the helper itself.
async function challenge(child: Sidecar, expectedVersion: string, tag: number) {
	const deadline = Date.now() + 10_000;
	const request = Uint8Array.of(tag);
	const reply = new Uint8Array(10);
	let sent = false;
	let used = 0;
	while (used < reply.length) {
		if (Date.now() >= deadline) throw new Error("Timed out waiting for the installed helper");
		if (!sent) sent = child.write(request) === 1;
		const count = child.read("stdout", reply.subarray(used));
		if (count === 0) throw new Error("Installed helper closed stdout before replying");
		if (count === null) await new Promise(resolve => setTimeout(resolve, 5));
		else used += count;
	}
	const version = new TextDecoder().decode(reply.subarray(0, 5));
	const pid = new DataView(reply.buffer).getUint32(6, true);
	if (!sent || version !== expectedVersion || reply[5] !== tag || !pid || child.wait() !== null) {
		throw new Error(`Unexpected installed helper reply for ${expectedVersion}: ${JSON.stringify({ version, pid, tag: reply[5] })}`);
	}
	return { version, pid };
}

// On success leave the process and stdin live through the real app exit.
export async function checkLiveHelper({ Sidecar, Updater, events }: typeof Electrobun, version: string, preparedHash?: string) {
	const child = Sidecar.start("witness");
	try {
		const before = await challenge(child, version, 1);
		if (preparedHash === undefined) return before;

		let approvals = 0;
		const veto = (event: { response: { allow: boolean } }) => {
			approvals++;
			event.response = { allow: false };
		};
		events.on("before-quit", veto);
		try { await Updater.applyUpdate(); }
		finally { events.off("before-quit", veto); }

		const staged = Updater.updateInfo();
		if (approvals !== 1 || !staged?.updateReady || staged.error || staged.hash !== preparedHash) {
			throw new Error(`Veto did not retain the prepared update: ${JSON.stringify({ approvals, staged })}`);
		}
		const after = await challenge(child, version, 2);
		if (after.pid !== before.pid) throw new Error("Quit veto replaced the running helper");
		return { ...after, vetoedHash: staged.hash };
	} catch (error) {
		child.release();
		throw error;
	}
}
