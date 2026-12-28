import { spawnSync } from "node:child_process";
import { mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { expect, test } from "bun:test";
import { EventEmitter } from "node:events";
import { claimInstance, releaseInstance, watchLaunchEvents, type LaunchEvent } from "./launch";

const cold = { kind: "url", url: "oauth://return?state=a%2Bb" } as const;
const file = { kind: "file", url: "file:///a%20b.txt" } as const;
const second = { kind: "second-instance" as const, cwd: "/tmp/é", argv: ["", "--", "a b"] };
const tick = () => new Promise(resolve => setTimeout(resolve, 0));

function source(...events: LaunchEvent[]) {
	const emitter = new EventEmitter();
	const queued = events.map(event => new TextEncoder().encode(JSON.stringify(event)));
	let wake: (() => void) | undefined;
	let attempts = 0;
	let registrations = 0;
	const watcher = watchLaunchEvents(emitter, signal => {
		registrations++;
		wake = signal;
		if (queued.length) signal(); // Synchronous wake during registration.
		return (dest, capacity, used) => {
			attempts++;
			const first = queued[0];
			if (!first) return 8;
			used[0] = first.length;
			if (capacity < first.length) return 7;
			dest.set(first);
			queued.shift();
			return 0;
		};
	});
	return {
		watcher, emitter, queued,
		attempts: () => attempts,
		registrations: () => registrations,
		push(event: LaunchEvent) {
			queued.push(new TextEncoder().encode(JSON.stringify(event)));
			if (queued.length === 1) wake?.(); // Core coalesces until the FIFO empties.
		},
	};
}

test("late listeners receive distinct cold opens once, including a large URL and file", async () => {
	const large = { kind: "url" as const, url: "test://" + "é".repeat(8000) };
	const s = source(cold, cold, large, file);
	s.watcher.attach();
	await tick();
	expect(s.attempts()).toBe(0);
	const legacy: string[] = [];
	const all: LaunchEvent[] = [];
	s.emitter.on("open-url", event => legacy.push(event.data.url));
	s.emitter.on("launch", event => all.push(event.data));
	expect(all).toEqual([]);
	await tick();
	expect(legacy).toEqual([cold.url, cold.url, large.url, file.url]);
	expect(all).toEqual([cold, cold, large, file]);
	expect(s.registrations()).toBe(1);
	const count = s.attempts();
	await tick();
	expect(s.attempts()).toBe(count);
	s.watcher.stop();
});

test("late URL and second-instance subscriptions do not consume each other's events", async () => {
	const s = source(second, cold);
	const urls: string[] = [];
	s.emitter.once("open-url", event => urls.push(event.data.url));
	await tick();
	expect(urls).toEqual([cold.url]);
	s.push(file);
	await tick();
	expect(s.queued).toHaveLength(1);
	const launches: LaunchEvent[] = [];
	s.emitter.on("launch", event => launches.push(event.data));
	await tick();
	expect(launches).toEqual([second, file]);
	s.watcher.stop();
});

test("reentrant subscription drains older pending events before newly eligible ones", async () => {
	const s = source(cold, second, file);
	const urls: string[] = [];
	const instances: unknown[] = [];
	s.emitter.on("second-instance", event => {
		instances.push(event.data);
		s.emitter.on("open-url", event => urls.push(event.data.url));
	});
	await tick();
	expect(instances).toEqual([{ argv: second.argv, cwd: second.cwd }]);
	expect(urls).toEqual([cold.url, file.url]);
	s.watcher.stop();
});

test("specific listeners added during launch start with the next event", async () => {
	const s = source(cold, file);
	const urls: string[] = [];
	const cancelled = () => urls.push("cancelled");
	s.emitter.on("open-url", cancelled);
	s.emitter.once("open-url", function (this: EventEmitter, event) {
		expect(this).toBe(s.emitter);
		urls.push(event.data.url);
	});
	s.emitter.once("launch", () => {
		s.emitter.off("open-url", cancelled);
		s.emitter.on("open-url", event => urls.push("late " + event.data.url));
	});
	await tick();
	expect(urls).toEqual([cold.url, "late " + file.url]);
	s.watcher.stop();
});

test("a failed launch handler cannot strand a coalesced FIFO or suppress other listeners", () => {
	// Run the queued microtasks explicitly, catching the exception as a process
	// uncaughtException handler would. No further Core wake until the last read.
	const original = globalThis.queueMicrotask;
	const tasks: Array<() => void> = [];
	const failures: unknown[] = [];
	const failure = new Error("failed handler");
	const seen: string[] = [];
	const s = source();
	try {
		globalThis.queueMicrotask = callback => { tasks.push(callback); };
		s.emitter.once("launch", () => { throw failure; });
		s.emitter.on("launch", event => seen.push(event.data.kind));
		s.emitter.on("open-url", event => seen.push(event.data.url));
		const flush = () => {
			while (tasks.length) {
				try { tasks.shift()!(); } catch (error) { failures.push(error); }
			}
		};
		flush();
		s.push(cold);
		s.push(second);
		flush();
		s.push(file);
		flush();
	} finally {
		globalThis.queueMicrotask = original;
		s.watcher.stop();
	}
	expect(failures).toEqual([failure]);
	expect(seen).toEqual(["url", cold.url, "second-instance", "file", file.url]);
	expect(s.queued).toHaveLength(0);
});

test("bounded backlog resumes on subscription without consuming overflow", async () => {
	const s = source(...Array<LaunchEvent>(130).fill(cold));
	s.emitter.on("second-instance", () => {});
	await tick();
	expect(s.queued).toHaveLength(2);
	let opens = 0;
	s.emitter.on("open-url", () => opens++);
	await tick();
	expect(opens).toBe(130);
	s.push(file);
	s.watcher.stop();
	await tick();
	expect(opens).toBe(130);
	expect(s.queued).toHaveLength(1);
});

test("legacy Core reports unavailable without dispatching an unsafe callback or assuming a role", async () => {
	const emitter = new EventEmitter();
	let subscribed = false;
	const watcher = watchLaunchEvents(emitter, () => { subscribed = true; return undefined; });
	emitter.on("launch", () => { throw new Error("unexpected delivery"); });
	await tick();
	expect(subscribed).toBe(true);
	expect(() => claimInstance(undefined, { identifier: "test", channel: "dev" })).toThrow("unavailable");
	expect(() => releaseInstance(undefined)).toThrow("unavailable");
	watcher.stop();
});

test("claims preserve argv verbatim, omit an unspecified cwd and reject a non-ok primary output", () => {
	const options = { identifier: "local.test", channel: "dev", profile: "📝" };
	let role = 0, status = 0;
	const requests: unknown[] = [];
	const api = {
		electrobunClaimInstance(bytes: Uint8Array, length: number, primary: Uint32Array) {
			expect(length).toBe(bytes.length);
			requests.push(JSON.parse(new TextDecoder().decode(bytes)));
			primary[0] = role;
			return status;
		},
		electrobunReleaseInstance: () => status,
	};
	expect(claimInstance(api, options)).toBe(false);
	role = 1;
	const explicit = { ...options, argv: ["--", "a b", "é", "", "é"], cwd: "/tmp/é" };
	expect(claimInstance(api, explicit)).toBe(true);
	expect(requests).toEqual([{ ...options, argv: process.argv.slice(2) }, explicit]);
	releaseInstance(api);
	status = 8;
	expect(() => claimInstance(api, options)).toThrow("would_block");
	expect(() => releaseInstance(api)).toThrow("would_block");
});

test("Bun launcher keeps the worker entrypoint and forwards the complete app argument tail", () => {
	const root = mkdtempSync(join(tmpdir(), "electrobun-launch-"));
	try {
		const entry = join(root, "index.js");
		writeFileSync(entry, 'console.log(JSON.stringify(process.argv));');
		const tail = ["--profile", "two words", "--", "🐇", "", "same", "same"];
		const child = spawnSync(process.execPath, [
			join(import.meta.dirname, "../__tests__/launchArgs.fixture.ts"), ...tail,
		], { cwd: root, timeout: 10000, encoding: "utf8" });
		expect(child.status, child.stderr).toBe(0);
		const argv = JSON.parse(child.stdout.trim().split("\n").at(-1)!);
		expect(realpathSync(argv[0])).toBe(realpathSync(process.execPath));
		expect(realpathSync(argv[1])).toBe(realpathSync(entry));
		expect(argv.slice(2)).toEqual(tail);
	} finally {
		rmSync(root, { recursive: true, force: true });
	}
});
