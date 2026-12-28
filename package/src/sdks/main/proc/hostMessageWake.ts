import { closeSync } from "node:fs";
import { Socket } from "node:net";
import { supportsLifecycleWake } from "./webviewLifecycle.ts";

type Stop = () => void;
type Attach = (wake: () => void) => Stop | undefined;
type Descriptors = {
	getHostMessageWakeupReadFD(): number;
	duplicateHostMessageWakeupReadFD(): number;
};

// A threadsafe JSCallback by itself doesn't keep a Bun worker alive. Deliver
// through a referenced port, both to keep it alive without a timer and to avoid
// reentering Core on a synchronous notification from this thread.
function watchBun(attach: Attach, drain: () => void): Stop | undefined {
	const { port1, port2 } = new MessageChannel();
	let active = true;
	let scheduled = false;
	port1.onmessage = () => {
		scheduled = false;
		if (active) drain();
	};
	let detach: Stop | undefined;
	const stop = () => {
		active = false;
		port1.close();
		port2.close();
		detach?.();
	};
	try {
		detach = attach(() => {
			if (!active || scheduled) return;
			scheduled = true;
			port2.postMessage(0);
		});
		return detach ? stop : undefined;
	} finally {
		if (!detach) stop();
	}
}

export function watchHostMessages(
	versions: { bun?: string; cottontail?: string },
	core: Descriptors,
	drain: () => void,
	attach: Attach,
	open = (options: { fd: number; readable: boolean; writable: boolean }) => new Socket(options),
): Stop {
	let stopped = false;
	let detach: Stop | undefined;
	let stream: Socket | undefined;
	let poll: ReturnType<typeof setInterval> | undefined;
	const fallback = (error?: unknown) => {
		if (stopped || poll !== undefined) return;
		if (error && (error as { code?: unknown }).code !== "EAGAIN") {
			console.error("host message wakeup failed, falling back to polling:", error);
		}
		poll = setInterval(drain, 16);
		stream?.destroy();
		drain();
	};

	// Cottontail exposes a Bun compatibility version but already has a working
	// pipe reader. Bun's Socket can silently ignore a duplicated pipe descriptor.
	const bun = typeof versions.cottontail !== "string" && typeof versions.bun === "string";
	try {
		if (bun) {
			if (supportsLifecycleWake(versions)) detach = watchBun(attach, drain);
		} else if (core.getHostMessageWakeupReadFD() >= 0) {
			const fd = core.duplicateHostMessageWakeupReadFD();
			if (fd < 0) throw new Error("could not duplicate host message readiness descriptor");
			try {
				stream = open({ fd, readable: true, writable: false });
			} catch (error) {
				closeSync(fd);
				throw error;
			}
			stream.on("data", () => { if (!stopped && poll === undefined) drain(); });
			stream.on("error", fallback);
			stream.on("end", () => fallback());
			stream.on("close", () => fallback());
		}
	} catch (error) {
		fallback(error);
	}
	// Drain messages that arrived before the listener was installed.
	if (poll === undefined) {
		if (detach || stream) drain();
		else fallback();
	}
	return () => {
		if (stopped) return;
		stopped = true;
		detach?.();
		stream?.destroy();
		if (poll !== undefined) clearInterval(poll);
	};
}
