import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, unlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import { assertElfBinaryArchitecture, verifyArchitectureDevkit, verifyNativeBinaries } from "./verify-architecture-devkit.mjs";
import { zigCompilerHostArchitecture } from "./zig-compiler-host.mjs";

const packageRoot = fileURLToPath(new URL("..", import.meta.url));
const packageVersion = JSON.parse(readFileSync(join(packageRoot, "package.json"), "utf8")).version;
const operatingSystems = { linux: "linux", darwin: "macos", win32: "win" };

function nativeBinary(platform, arch) {
	if (platform === "win32") {
		const bytes = Buffer.alloc(256);
		bytes.writeUInt16LE(0x5a4d, 0);
		bytes.writeUInt32LE(128, 0x3c);
		bytes.writeUInt32LE(0x4550, 128);
		bytes.writeUInt16LE(arch === "arm64" ? 0xaa64 : 0x8664, 132);
		return bytes;
	}
	if (platform === "darwin") {
		const bytes = Buffer.alloc(56);
		bytes.writeUInt32LE(0xfeedfacf, 0);
		bytes.writeUInt32LE(arch === "arm64" ? 0x0100000c : 0x01000007, 4);
		bytes.writeUInt32LE(1, 16);
		bytes.writeUInt32LE(24, 20);
		bytes.writeUInt32LE(0x32, 32);
		bytes.writeUInt32LE(24, 36);
		bytes.writeUInt32LE(1, 40);
		bytes.writeUInt32LE(14 << 16, 44);
		return bytes;
	}
	const bytes = Buffer.alloc(64);
	bytes.writeUInt32BE(0x7f454c46, 0);
	bytes[4] = 2;
	bytes[5] = 1;
	bytes[6] = 1;
	bytes.writeUInt16LE(2, 16);
	bytes.writeUInt16LE(arch === "arm64" ? 183 : 62, 18);
	bytes.writeUInt32LE(1, 20);
	bytes.writeUInt16LE(64, 52);
	return bytes;
}

function temporaryDirectory(t) {
	const root = mkdtempSync(join(tmpdir(), "electrobun-architecture-"));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	return root;
}

function fixture(t, platform = "linux", arch = "arm64") {
	const root = temporaryDirectory(t);
	const manifest = JSON.parse(readFileSync(new URL("./fixtures/native-devkit.macos-arm64.json", import.meta.url), "utf8"));
	manifest.product.version = packageVersion;
	manifest.target = { os: operatingSystems[platform], arch };
	const runtime = manifest.layout.runtime;
	for (const key of Object.keys(runtime)) {
		if (["main", "preloadFull", "preloadSandboxed"].includes(key)) continue;
		const projectPath = value => platform === "win32"
			? value.endsWith(".dylib") ? value.replace(/\.dylib$/, ".dll") : `${value}.exe`
			: platform === "linux" ? value.replace(/\.dylib$/, ".so") : value;
		runtime[key] = Array.isArray(runtime[key]) ? runtime[key].map(projectPath) : projectPath(runtime[key]);
	}
	const sdk = manifest.layout.sdks;
	for (const directory of [...Object.values(sdk).map(value => value.root), sdk.javascript.preload, sdk.odin.collection]) {
		mkdirSync(join(root, directory), { recursive: true });
	}
	for (const path of [sdk.javascript.main, sdk.javascript.browser, sdk.javascript.config,
		...Object.values(sdk.javascript.exports), sdk.zig.entrypoint, sdk.go.manifest, sdk.rust.manifest, sdk.odin.entrypoint,
		`${sdk.go.root}/electrobun.go`, `${sdk.rust.root}/electrobun.rs`]) {
		mkdirSync(dirname(join(root, path)), { recursive: true });
		writeFileSync(join(root, path), "source projection");
	}
	writeFileSync(join(root, sdk.go.manifest), "module electrobun\n\ngo 1.26.0\n");
	for (const [key, paths] of Object.entries(runtime)) {
		for (const path of [paths].flat()) {
			mkdirSync(dirname(join(root, path)), { recursive: true });
			writeFileSync(join(root, path), ["main", "preloadFull", "preloadSandboxed"].includes(key)
				? "// runtime source" : nativeBinary(platform, arch));
		}
	}
	const save = () => writeFileSync(join(root, "native-devkit.json"), JSON.stringify(manifest));
	save();
	return { root, manifest, save, options: { platform, arch } };
}

for (const platform of ["linux", "darwin", "win32"]) {
	for (const arch of ["x64", "arm64"]) {
		test(`verifies manifest, SDK projections and native runtime binaries for ${platform}-${arch}`, t => {
			const f = fixture(t, platform, arch);
			const result = verifyArchitectureDevkit(f.root, f.options);
			assert.equal(result.version, packageVersion);
			assert.equal(result.manifest.target.os, operatingSystems[platform]);
			assert.ok(result.count >= 12);
			writeFileSync(join(f.root, f.manifest.layout.runtime.coreLibrary), nativeBinary(platform, arch === "arm64" ? "x64" : "arm64"));
			assert.throws(() => verifyArchitectureDevkit(f.root, f.options), /Expected|requires .* Mach-O slice/);
		});
	}
}

test("rejects absent devkits, wrong schema, wrong target and stale release versions", t => {
	const f = fixture(t);
	assert.throws(() => verifyArchitectureDevkit(join(f.root, "missing"), f.options), /ENOENT/);
	for (const [mutate, pattern] of [
		[manifest => { manifest.schemaVersion = 2; }, /schemaVersion must be 1/],
		[manifest => { manifest.target.os = "macos"; }, /target .* does not match/],
		[manifest => { manifest.target.arch = "x64"; }, /target .* does not match/],
		[manifest => { manifest.product.version = "0.0.0-stale"; }, /does not match package version/],
	]) {
		const original = structuredClone(f.manifest);
		mutate(f.manifest);
		f.save();
		assert.throws(() => verifyArchitectureDevkit(f.root, f.options), pattern);
		Object.assign(f.manifest, original);
	}
	f.save();
	rmSync(join(f.root, "native-devkit.json"));
	assert.throws(() => verifyArchitectureDevkit(f.root, f.options), /ENOENT/);
});

test("rejects missing SDK source projections and runtime binaries, including optional declared assets", t => {
	for (const projection of ["zig-sdk/electrobun.zig", "go-sdk/electrobun.go", "rust-sdk/electrobun.rs", "api/sdks/main/entries/updater.ts", "headless-installer"]) {
		const f = fixture(t);
		rmSync(join(f.root, projection));
		assert.throws(() => verifyArchitectureDevkit(f.root, f.options), /declared path does not exist|ENOENT/);
	}
	const f = fixture(t);
	rmSync(join(f.root, f.manifest.layout.runtime.launcher));
	mkdirSync(join(f.root, f.manifest.layout.runtime.launcher));
	assert.throws(() => verifyArchitectureDevkit(f.root, f.options), /Expected file for devkit projection/);
});

test("rejects traversal and symlink escapes while allowing internal symlink aliases", t => {
	const f = fixture(t);
	f.manifest.layout.runtime.launcher = "../launcher";
	f.save();
	assert.throws(() => verifyArchitectureDevkit(f.root, f.options), /normalized POSIX path/);
	const outside = temporaryDirectory(t);
	writeFileSync(join(outside, "launcher"), nativeBinary("linux", "arm64"));
	symlinkSync(outside, join(f.root, "escape"), "junction");
	f.manifest.layout.runtime.launcher = "escape/launcher";
	f.save();
	assert.throws(() => verifyArchitectureDevkit(f.root, f.options), /Path escapes artifact root/);
	assert.throws(() => verifyNativeBinaries(f.root, f.options), /Path escapes artifact root/);
	unlinkSync(join(f.root, "escape"));
	symlinkSync(join(f.root, "zig-sdk"), join(f.root, "alias"), "junction");
	f.manifest.layout.sdks.zig.entrypoint = "alias/electrobun.zig";
	f.manifest.layout.runtime.launcher = "launcher";
	f.save();
	assert.equal(verifyArchitectureDevkit(f.root, f.options).arch, "arm64");
});

test("ELF validation rejects wrong class, endianness, machine, header and truncated binaries", t => {
	const root = temporaryDirectory(t);
	const path = join(root, "main");
	for (const mutate of [
		bytes => { bytes[4] = 1; }, bytes => { bytes[5] = 2; }, bytes => { bytes[6] = 0; },
		bytes => bytes.writeUInt16LE(62, 18), bytes => bytes.writeUInt16LE(40, 18),
		bytes => bytes.writeUInt16LE(0, 52), bytes => bytes.writeUInt16LE(1, 16),
	]) {
		const bytes = nativeBinary("linux", "arm64");
		mutate(bytes);
		writeFileSync(path, bytes);
		assert.throws(() => assertElfBinaryArchitecture(path, "arm64"), /Expected/);
	}
	for (const bytes of [Buffer.from("not ELF"), nativeBinary("linux", "arm64").subarray(0, 63)]) {
		writeFileSync(path, bytes);
		assert.throws(() => assertElfBinaryArchitecture(path, "arm64"), /Expected/);
	}
});

test("binary-only check requires actual entrypoint binaries and scans nested dependencies", t => {
	const root = temporaryDirectory(t);
	const options = { platform: "linux", arch: "arm64", requiredPaths: ["app/main"] };
	mkdirSync(join(root, "app"));
	writeFileSync(join(root, "app", "main"), nativeBinary("linux", "arm64"));
	writeFileSync(join(root, "app", "core.so"), nativeBinary("linux", "arm64"));
	writeFileSync(join(root, "app", "readme.txt"), "ignored source");
	assert.equal(verifyNativeBinaries(root, options).count, 2);
	writeFileSync(join(root, "app", "main"), "text instead of the app");
	assert.throws(() => verifyNativeBinaries(root, options), /Expected a 64-bit/);
	writeFileSync(join(root, "app", "main"), nativeBinary("linux", "arm64"));
	writeFileSync(join(root, "app", "core.so"), nativeBinary("linux", "x64"));
	assert.throws(() => verifyNativeBinaries(root, options), /Expected arm64 ELF, found x64/);
	writeFileSync(join(root, "app", "core.so"), "corrupted library");
	assert.throws(() => verifyNativeBinaries(root, options), /Expected a 64-bit/);
	for (const path of ["../main", "/main", "app\\main", "app/../main"]) {
		assert.throws(() => verifyNativeBinaries(root, { ...options, requiredPaths: [path] }), /must be relative/);
	}
	assert.throws(() => verifyNativeBinaries(root, { ...options, requiredPaths: ["absent"] }), /ENOENT/);
});

test("binary-only check fails closed on wrong platform, empty roots and invalid targets", t => {
	const root = temporaryDirectory(t);
	const options = { platform: "linux", arch: "arm64" };
	assert.throws(() => verifyNativeBinaries(root, options), /No native binaries/);
	writeFileSync(join(root, "main"), nativeBinary("win32", "arm64"));
	assert.throws(() => verifyNativeBinaries(root, options), /Expected linux binary, found win32/);
	assert.throws(() => verifyNativeBinaries(root, { platform: "win", arch: "arm64" }), /Unsupported native platform/);
	assert.throws(() => verifyNativeBinaries(root, { platform: "linux", arch: "riscv64" }), /Unsupported native architecture/);
});

test("Mach-O reuse preserves the release deployment target ceiling", t => {
	const f = fixture(t, "darwin", "x64");
	const bytes = nativeBinary("darwin", "x64");
	bytes.writeUInt32LE(26 << 16, 44);
	writeFileSync(join(f.root, f.manifest.layout.runtime.launcher), bytes);
	assert.throws(() => verifyArchitectureDevkit(f.root, f.options), /exceeding Electrobun's supported/);
});

test("CLI validates a supplied devkit against checkout version and rejects invalid invocations", t => {
	const f = fixture(t, process.platform, zigCompilerHostArchitecture());
	const script = fileURLToPath(new URL("./verify-architecture-devkit.mjs", import.meta.url));
	const run = args => spawnSync(process.execPath, [script, ...args], { encoding: "utf8", timeout: 30_000 });
	const valid = run([f.root]);
	assert.equal(valid.status, 0, valid.stderr);
	assert.match(valid.stdout, /Verified \d+ native binaries/);
	assert.equal(run(["--binaries-only", f.root]).status, 0);
	f.manifest.product.version = "0.0.0-stale";
	f.save();
	assert.match(run([f.root]).stderr, /does not match package version/);
	assert.equal(run(["--binaries-only"]).status, 1);
	assert.equal(run(["--unknown"]).status, 1);
	assert.match(run(["--help"]).stdout, /\[dist\]/);
});
