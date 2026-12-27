import { afterEach, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import {
	chmodSync, copyFileSync, mkdirSync, mkdtempSync, readFileSync,
	readdirSync, rmSync, statSync, symlinkSync, writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { assertSidecarArchitecture } from "./sidecar-architecture";
import { findSidecarResources, stageBinarySidecars } from "./stage-sidecars";
import { validateSidecarManifest, type SidecarTarget } from "./sidecars";

const roots: string[] = [];
afterEach(() => {
	for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

function fixture(target: SidecarTarget = "linux-x64") {
	const projectRoot = mkdtempSync(join(tmpdir(), "sidecar 专案 "));
	roots.push(projectRoot);
	const build = join(projectRoot, "build");
	const app = join(build, "Test App.app");
	const root = target.startsWith("macos-") ? join(app, "Contents") : app;
	const bin = join(root, target.startsWith("macos-") ? "MacOS" : "bin");
	const resourcesDir = join(root, "Resources");
	mkdirSync(bin, { recursive: true });
	mkdirSync(resourcesDir);
	writeFileSync(join(bin, target.startsWith("win-") ? "launcher.exe" : "launcher"), "");
	return { projectRoot, resourcesDir, build, target };
}

// Minimal executable headers for all target variants, independent of the host.
function header(target: SidecarTarget) {
	const bytes = new Uint8Array(256);
	const view = new DataView(bytes.buffer);
	const arm = target.endsWith("-arm64");
	if (target.startsWith("win-")) {
		view.setUint16(0, 0x5a4d, true);
		view.setUint32(0x3c, 64, true);
		view.setUint32(64, 0x4550, true);
		view.setUint16(68, arm ? 0xaa64 : 0x8664, true);
		view.setUint16(84, 112, true);
		view.setUint16(86, 2, true);
		view.setUint16(88, 0x20b, true);
	} else if (target.startsWith("macos-")) {
		view.setUint32(0, 0xfeedfacf, true);
		view.setUint32(4, arm ? 0x0100000c : 0x01000007, true);
		view.setUint32(12, 2, true);
	} else {
		view.setUint32(0, 0x7f454c46);
		bytes.set([2, 1, 1], 4);
		view.setUint16(16, 3, true);
		view.setUint16(18, arm ? 183 : 62, true);
		view.setUint32(20, 1, true);
		view.setUint32(24, 1, true);
		view.setUint16(52, 64, true);
	}
	return bytes;
}

const targets = ["linux-x64", "linux-arm64", "macos-x64", "macos-arm64", "win-x64", "win-arm64"] as const;
for (const target of targets) {
	test(`${target} selects the wrapped app, checks architecture and preserves companion layout`, () => {
		const env = fixture(target);
		expect(findSidecarResources(env.build, target)).toBe(env.resourcesDir);
		const vendor = join(env.projectRoot, "my tools");
		mkdirSync(join(vendor, "tools"), { recursive: true });
		const binary = "tools/helper.exe";
		const file = join(vendor, binary);
		writeFileSync(file, header(target), { mode: 0o755 });
		for (const other of targets) {
			if (target !== other) expect(() => assertSidecarArchitecture(file, other)).toThrow();
		}
		writeFileSync(join(vendor, "tools/文.txt"), "abc", { mode: 0o644 });
		const sidecars = { worker: { root: "my tools", binary: { [target]: binary }, files: ["tools/文.txt"] } };
		const result = stageBinarySidecars({ ...env, sidecars })!;
		const dest = join(env.resourcesDir, "sidecars");
		const json = readFileSync(join(dest, "sidecars.json"), "utf8");
		expect(validateSidecarManifest(JSON.parse(json), target)).toEqual(result.manifest);
		expect(result.manifest.sidecars["worker"]?.executable).toBe("worker/tools/helper.exe");
		expect(result.helperBytes["worker"]).toBe(259);
		expect(result.totalBytes).toBe(Buffer.byteLength(json) + 259);
		expect(readFileSync(join(dest, "worker/tools/文.txt"), "utf8")).toBe("abc");
		if (process.platform !== "win32") {
			expect(statSync(join(dest, "worker", binary)).mode & 0o111).toBe(0o111);
			expect(statSync(join(dest, "worker/tools/文.txt")).mode & 0o111).toBe(0);
		}
		expect(() => stageBinarySidecars({ ...env, sidecars })).toThrow("exists");
		expect(readFileSync(join(dest, "sidecars.json"), "utf8")).toBe(json);
	});
}

test("an actual host executable runs from the staged manifest without a toolchain", () => {
	const os = process.platform === "darwin" ? "macos" : process.platform === "win32" ? "win" : "linux";
	const target = `${os}-${process.arch}` as SidecarTarget;
	const env = fixture(target);
	const windows = os === "win";
	const binary = windows ? "tool.exe" : "tool";
	const source = windows ? process.execPath : "/usr/bin/true";
	copyFileSync(source, join(env.projectRoot, binary));
	const { manifest } = stageBinarySidecars({ ...env, sidecars: { worker: { binary } } })!;
	const path = join(env.resourcesDir, "sidecars", manifest.sidecars["worker"]!.executable);
	const result = spawnSync(path, windows ? ["--version"] : [], { shell: false });
	expect(result.status).toBe(0);
});

test("an empty declaration leaves no manifest, runtime or directory", () => {
	const env = fixture();
	expect(stageBinarySidecars({ ...env, sidecars: undefined })).toBeUndefined();
	expect(readdirSync(env.resourcesDir)).toEqual([]);
});

test("unsupported source builds, invalid binary and missing companions never leave a partial tree", () => {
	const env = fixture();
	const worker = { binary: "tool" };
	writeFileSync(join(env.projectRoot, "tool"), header(env.target), { mode: 0o755 });
	writeFileSync(join(env.projectRoot, "bad"), "broken", { mode: 0o755 });
	for (const other of [
		{ binary: "bad" }, { binary: "missing" }, { ...worker, files: ["missing"] },
		{ mainProcess: "zig" as const }, { binary: "build" },
	]) {
		expect(() => stageBinarySidecars({ ...env, sidecars: { worker, other } })).toThrow();
		expect(readdirSync(env.resourcesDir)).toEqual([]);
	}
});

test.skipIf(process.platform === "win32")("rejects non-executable files and links in every source path", () => {
	const env = fixture();
	const file = join(env.projectRoot, "tool");
	writeFileSync(file, header(env.target));
	const worker = { binary: "tool" };
	chmodSync(file, 0o644);
	expect(() => stageBinarySidecars({ ...env, sidecars: { worker } })).toThrow("permission");
	chmodSync(file, 0o755);
	symlinkSync(file, join(env.projectRoot, "link"));
	symlinkSync(env.projectRoot, join(env.projectRoot, "dir"));
	for (const config of [
		{ binary: "link" }, { ...worker, root: "dir" }, { ...worker, files: ["link"] },
		{ binary: "dir/tool" },
	]) {
		expect(() => stageBinarySidecars({ ...env, sidecars: { worker: config } })).toThrow();
	}
	expect(readdirSync(env.resourcesDir)).toEqual([]);
});

test("rejects libraries and malformed universal slices even when the CPU field matches", () => {
	const { projectRoot } = fixture();
	const path = join(projectRoot, "lib");
	const pe = header("win-x64");
	pe[87] = 0x20; // IMAGE_FILE_DLL
	const elf = header("linux-x64");
	elf[24] = 0; // shared object with no entry
	const mach = header("macos-arm64");
	mach[12] = 6; // MH_DYLIB
	const fat = new Uint8Array(32 + mach.length);
	const view = new DataView(fat.buffer);
	view.setUint32(0, 0xcafebabe);
	view.setUint32(4, 1);
	view.setUint32(8, 0x0100000c);
	view.setUint32(16, 32);
	view.setUint32(20, mach.length);
	fat.set(header("macos-x64"), 32); // table claims ARM but slice contains x64
	for (const [target, image] of [
		["win-x64", pe], ["linux-x64", elf], ["macos-arm64", mach], ["macos-arm64", fat],
	] as const) {
		writeFileSync(path, image);
		expect(() => assertSidecarArchitecture(path, target)).toThrow();
	}
});

test("bundle discovery never guesses between two apps or follows the wrong platform layout", () => {
	const { build, target } = fixture();
	expect(() => findSidecarResources(build, "macos-arm64")).toThrow("found 0");
	mkdirSync(join(build, "second", "bin"), { recursive: true });
	mkdirSync(join(build, "second", "Resources"));
	writeFileSync(join(build, "second", "bin", "launcher"), "");
	expect(() => findSidecarResources(build, target)).toThrow("found 2");
});

test("rejects manifests over the supervisor read limit before publication", () => {
	const env = fixture();
	const binary = "tool";
	writeFileSync(join(env.projectRoot, binary), header(env.target), { mode: 0o755 });
	const sidecars = { worker: { binary, launch: { env: ["X".repeat(1024 * 1024)] } } };
	expect(() => stageBinarySidecars({ ...env, sidecars })).toThrow("1 MiB");
	expect(readdirSync(env.resourcesDir)).toEqual([]);
});
