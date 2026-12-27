import { expect, test } from "bun:test";
import { compileLinuxWrapper, linuxWrapperObjects } from "./linux-wrapper-build";

const sources = ["nativeWrapper", "global_shortcuts", "wayland_screen_capture", "wayland_pipewire_capture", "webview_html"];
const nextTurn = () => new Promise<void>((resolve) => setImmediate(resolve));

test("one CPU builds each shared GTK and CEF object serially", async () => {
	const built: string[] = [];
	let busy = false;
	await compileLinuxWrapper(1, async ({ source, object }) => {
		expect(busy).toBe(false);
		busy = true;
		await nextTurn();
		const name = sources[built.length];
		const folder = name === "webview_html" ? "shared" : "linux";
		expect(source).toBe(`src/native/${folder}/${name}.cpp`);
		built.push(object);
		busy = false;
	});
	expect(built).toEqual(sources.map((name) => `src/native/linux/build/${name}.o`));
	expect(built).toEqual(linuxWrapperObjects);
});

test("large hosts overlap the wrapper with one small compilation at a time", async () => {
	const wrapper = Promise.withResolvers<void>();
	const started: string[] = [];
	const finished: string[] = [];
	let active = 0;
	let peak = 0;
	const build = compileLinuxWrapper(64, async ({ object }) => {
		started.push(object);
		peak = Math.max(peak, ++active);
		if (object === linuxWrapperObjects[0]) await wrapper.promise;
		else await Promise.resolve();
		finished.push(object);
		--active;
	});
	await nextTurn();
	expect(started).toEqual(linuxWrapperObjects);
	expect(finished).toEqual(linuxWrapperObjects.slice(1));
	expect(peak).toBe(2);
	wrapper.resolve();
	await build;
	expect(finished).toEqual([...linuxWrapperObjects.slice(1), ...linuxWrapperObjects.slice(0, 1)]);
});

for (const failed of linuxWrapperObjects.slice(0, 2)) {
	test(`waits for the other compiler after ${failed} fails and starts no more work`, async () => {
		const hold = Promise.withResolvers<void>();
		const failure = new Error(failed);
		const started: string[] = [];
		let settled = false;
		const build = compileLinuxWrapper(2, async ({ object }) => {
			started.push(object);
			if (object === failed) throw failure;
			await hold.promise;
		}).catch((error) => {
			settled = true;
			return error;
		});
		await nextTurn();
		expect(settled).toBe(false);
		hold.resolve();
		expect(await build).toBe(failure);
		expect(started).toEqual(linuxWrapperObjects.slice(0, 2));
	});
}

test("retains diagnostics from simultaneous compiler failures", async () => {
	const error = await compileLinuxWrapper(2, async ({ object }) => {
		throw new Error(object);
	}).catch((failure) => failure);
	expect(error).toBeInstanceOf(AggregateError);
	expect(error.errors.map((failure: Error) => failure.message)).toEqual(linuxWrapperObjects.slice(0, 2));
});
