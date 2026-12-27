import { expect, test } from "bun:test";
import { join } from "node:path";
import { compileWrapper, linuxWrapper, macosWrapper, windowsWrapper, wrapperTraceFlags } from "../../scripts/native-wrapper-build.mjs";

const linuxWrapperObjects = linuxWrapper.objects;

test("compiler traces are opt-in and use one dependency file per object", () => {
	const directory = "trace directory";
	expect(wrapperTraceFlags(undefined, "native.o")).toEqual([]);
	expect(wrapperTraceFlags("")).toEqual([]);
	expect(wrapperTraceFlags(directory)).toEqual(["/sourceDependencies", directory]);
	for (const { objects } of [linuxWrapper, macosWrapper]) {
		const paths = new Set<string>();
		for (const object of objects) {
			const base = object.split("/").at(-1)!;
			const file = join(directory, base.replace(/\.o$/, ".d"));
			expect(wrapperTraceFlags(directory, object)).toEqual(["-MMD", "-MF", file, "-MT", base]);
			paths.add(file);
		}
		expect(paths.size).toBe(objects.length);
	}
});

const sources = ["nativeWrapper", "global_shortcuts", "wayland_screen_capture", "wayland_pipewire_capture", "webview_html", "wgpu_cube", "wgpu_request", "wgpu_readback", "wgpu_status"];
const nextTurn = () => new Promise<void>((resolve) => setImmediate(resolve));

test("one CPU builds each shared GTK and CEF object serially", async () => {
	const built: string[] = [];
	let busy = false;
	await compileWrapper(linuxWrapper, 1, async ({ source, object }) => {
		expect(busy).toBe(false);
		busy = true;
		await nextTurn();
		const name = sources[built.length];
		if (name === undefined) throw new Error(`Unexpected wrapper source: ${source}`);
		const folder = name === "webview_html" || name.startsWith("wgpu_") ? "shared" : "linux";
		expect(source).toBe(`src/native/${folder}/${name}.cpp`);
		built.push(object);
		busy = false;
	});
	expect(built).toEqual(sources.map((name) => `src/native/linux/build/${name}.o`));
	expect(built).toEqual(linuxWrapperObjects);
});

test("macOS compiles Objective-C++ and C++ sources into separate link inputs", async () => {
	const built = new Map<string, string>();
	await compileWrapper(macosWrapper, 2, async ({ source, object }) => {
		built.set(source, object);
	});
	expect(built).toEqual(new Map([
		["src/native/macos/nativeWrapper.mm", "src/native/macos/build/nativeWrapper.o"],
		["src/native/macos/ui_text.cpp", "src/native/macos/build/ui_text.o"],
		["src/native/shared/webview_html.cpp", "src/native/macos/build/webview_html.o"],
		["src/native/shared/wgpu_cube.cpp", "src/native/macos/build/wgpu_cube.o"],
		["src/native/shared/wgpu_request.cpp", "src/native/macos/build/wgpu_request.o"],
		["src/native/shared/wgpu_readback.cpp", "src/native/macos/build/wgpu_readback.o"],
		["src/native/shared/wgpu_status.cpp", "src/native/macos/build/wgpu_status.o"],
	]));
	expect(macosWrapper.objects).toEqual([...built.values()]);
});

test("every wrapper object has one source and one platform build directory", () => {
	const objects = new Set<string>();
	for (const plan of [linuxWrapper, macosWrapper, windowsWrapper]) {
		for (const unit of plan.units) {
			expect(objects.has(unit.object)).toBe(false);
			objects.add(unit.object);
		}
		expect(plan.objects).toEqual(plan.units.map(unit => unit.object));
	}
	expect(windowsWrapper.objects.every(name => name.endsWith(".obj"))).toBe(true);
});

test("large hosts overlap the wrapper with one small compilation at a time", async () => {
	const wrapper = Promise.withResolvers<void>();
	const started: string[] = [];
	const finished: string[] = [];
	let active = 0;
	let peak = 0;
	const build = compileWrapper(linuxWrapper, 64, async ({ object }) => {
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
		const build = compileWrapper(linuxWrapper, 2, async ({ object }) => {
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
	const error = await compileWrapper(linuxWrapper, 2, async ({ object }) => {
		throw new Error(object);
	}).catch((failure) => failure);
	expect(error).toBeInstanceOf(AggregateError);
	expect(error.errors.map((failure: Error) => failure.message)).toEqual(linuxWrapperObjects.slice(0, 2));
});
