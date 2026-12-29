import { describe, expect, it } from "bun:test";
import { readFileSync } from "fs";
import { join } from "path";
import {
	ELECTROBUN_CORE_ABI,
	ELECTROBUN_GO_SDK_MODULE,
	ELECTROBUN_JAVASCRIPT_SDK_EXPORTS,
	ELECTROBUN_SDK_ABI,
	NATIVE_DEVKIT_MANIFEST_FILENAME,
	createNativeDevkitManifest,
	nativeDevkitTarget,
	serializeNativeDevkitManifest,
	type NativeDevkitManifest,
} from "./native-devkit-manifest";
import { GO_VERSION } from "./go-version";
import { ODIN_VERSION, odinReleaseForTarget } from "./odin-version";
import { RUST_VERSION } from "./rust-version";
import { ZIG_VERSION } from "./build-dependencies";
import { BUN_VERSION } from "./bun-version";
import { COTTONTAIL_VERSION } from "./cottontail-version";

const targets: Array<{
	target: NativeDevkitManifest["target"];
	expected: Partial<NativeDevkitManifest["layout"]["runtime"]>;
}> = [
	{
		target: { os: "macos", arch: "arm64" },
		expected: {
			launcher: "launcher",
			coreLibrary: "libElectrobunCore.dylib",
			nativeWrapper: "libNativeWrapper.dylib",
			wgpuLibrary: "libwebgpu_dawn.dylib",
			wgpuAuxiliaryLibraries: ["libElectrobunUI.dylib"],
		},
	},
	{
		target: { os: "linux", arch: "x64" },
		expected: {
			launcher: "launcher",
			coreLibrary: "libElectrobunCore.so",
			nativeWrapper: "libNativeWrapper.so",
			nativeWrapperCef: "libNativeWrapper_cef.so",
			wgpuLibrary: "libwebgpu_dawn.so",
			wgpuAuxiliaryLibraries: ["libElectrobunUI.so"],
		},
	},
	{
		target: { os: "win", arch: "arm64" },
		expected: {
			launcher: "launcher.exe",
			extractor: "extractor.exe",
			coreLibrary: "ElectrobunCore.dll",
			nativeWrapper: "libNativeWrapper.dll",
			wgpuLibrary: "webgpu_dawn.dll",
			wgpuAuxiliaryLibraries: ["d3dcompiler_47.dll", "ElectrobunUI.dll"],
			zigAsar: "zig-asar/arm64/zig-asar.exe",
		},
	},
	{
		target: { os: "win", arch: "x64" },
		expected: {
			launcher: "launcher.exe",
			extractor: "extractor.exe",
			coreLibrary: "ElectrobunCore.dll",
			nativeWrapper: "libNativeWrapper.dll",
			wgpuLibrary: "webgpu_dawn.dll",
			wgpuAuxiliaryLibraries: ["d3dcompiler_47.dll", "ElectrobunUI.dll"],
			zigAsar: "zig-asar/x64/zig-asar.exe",
		},
	},
];

function manifestPaths(manifest: NativeDevkitManifest): string[] {
	const { wgpuAuxiliaryLibraries, ...runtime } = manifest.layout.runtime;
	const runtimePaths = [
		...Object.values(runtime).filter((path): path is string => path !== undefined),
		...wgpuAuxiliaryLibraries,
	];
	const sdk = manifest.layout.sdks;
	return [
		...runtimePaths,
		sdk.javascript.root,
		sdk.javascript.main,
		sdk.javascript.browser,
		sdk.javascript.config,
		sdk.javascript.preload,
		...Object.values(sdk.javascript.exports),
		sdk.zig.root,
		sdk.zig.entrypoint,
		sdk.rust.root,
		sdk.rust.manifest,
		sdk.go.root,
		sdk.go.manifest,
		sdk.odin.root,
		sdk.odin.entrypoint,
		sdk.odin.collection,
	];
}

describe("native devkit manifest", () => {
	it("adds the Bun AOT capability only to supporting launchers on every target", () => {
		for (const os of ["macos", "linux", "win"] as const) {
			for (const arch of ["arm64", "x64"] as const) {
				const options = {
					productVersion: "2.0.9",
					target: { os, arch },
					...(os !== "win" && { sidecarOwnerVersion: 1 as const }),
				};
				const base = createNativeDevkitManifest(options);
				expect(base).not.toHaveProperty("bunAotVersion");
				const kit = createNativeDevkitManifest({ ...options, bunAotVersion: 1 });
				expect(JSON.parse(serializeNativeDevkitManifest(kit))).toEqual({
					...base,
					bunAotVersion: 1,
				});
			}
		}
	});

	it("refuses to generate an unsupported Bun AOT protocol", () => {
		expect(() => createNativeDevkitManifest({
			productVersion: "2.0.9",
			target: { os: "linux", arch: "x64" },
			// @ts-expect-error Exercise an invalid caller without TypeScript checking.
			bunAotVersion: 2,
		})).toThrow(/bunAotVersion/);
	});

	it("declares the paired sidecar protocol only for matching POSIX builds", () => {
		for (const { target } of targets) {
			const options = { productVersion: "2.0.0", target };
			expect(createNativeDevkitManifest(options)).not.toHaveProperty("sidecarOwnerVersion");
			const paired = () => createNativeDevkitManifest({ ...options, sidecarOwnerVersion: 1 });
			if (target.os === "win") expect(paired).toThrow(/POSIX/);
			else expect(paired().sidecarOwnerVersion).toBe(1);
		}
	});
	it.each([
		"02.0.0",
		"2.0.0-beta.01",
		"^2.0.0",
		"latest",
		"file:../electrobun",
		"2.0.0\n",
	])("rejects non-exact product version %s", (productVersion) => {
		expect(() =>
			createNativeDevkitManifest({
				productVersion,
				target: { os: "macos", arch: "arm64" },
			}),
		).toThrow("must be an exact SemVer 2.0.0 version");
	});

	it("matches the cross-consumer contract fixture", () => {
		const fixture = JSON.parse(
			readFileSync(
				join(
					import.meta.dirname,
					"../../scripts/fixtures/native-devkit.macos-arm64.json",
				),
				"utf8",
			),
		);
		const manifest = createNativeDevkitManifest({
			productVersion: "2.0.0-beta.1",
			target: { os: "macos", arch: "arm64" },
		});

		expect(manifest).toEqual(fixture);
	});

	it("has a stable filename and explicit product/ABI identity", () => {
		const manifest = createNativeDevkitManifest({
			productVersion: "2.0.0-beta.1",
			target: { os: "macos", arch: "arm64" },
		});

		expect(NATIVE_DEVKIT_MANIFEST_FILENAME).toBe("native-devkit.json");
		expect(manifest.schemaVersion).toBe(1);
		expect(manifest.product).toEqual({
			name: "electrobun",
			version: "2.0.0-beta.1",
		});
		expect(manifest.abi).toEqual({
			core: ELECTROBUN_CORE_ABI,
			sdk: ELECTROBUN_SDK_ABI,
		});
	});

	it("records the native compiler defaults from their canonical pins", () => {
		const manifest = createNativeDevkitManifest({
			productVersion: "2.0.0",
			target: { os: "linux", arch: "x64" },
		});

		expect(manifest.toolchains).toEqual({
			zig: { defaultVersion: ZIG_VERSION },
			rust: { defaultVersion: RUST_VERSION },
			go: { defaultVersion: GO_VERSION },
			odin: { defaultVersion: ODIN_VERSION },
			bun: { defaultVersion: BUN_VERSION },
			cottontail: { defaultVersion: COTTONTAIL_VERSION },
		});
		expect(Object.keys(manifest.toolchains)).toEqual([
			"zig",
			"rust",
			"go",
			"odin",
			"bun",
			"cottontail",
		]);
	});

	it("pins the default bun toolchain instead of distributing a runtime", () => {
		const manifest = createNativeDevkitManifest({
			productVersion: "2.0.0",
			target: { os: "linux", arch: "x64" },
		});

		expect(manifest.toolchains.bun).toEqual({ defaultVersion: BUN_VERSION });
		expect(manifest).not.toHaveProperty("runtimes");
		expect(manifest.layout.runtime).not.toHaveProperty("bun");
	});

	it("preserves the requested Windows and Linux architectures", () => {
		expect(nativeDevkitTarget("win", "arm64")).toEqual({
			os: "win",
			arch: "arm64",
		});
		expect(nativeDevkitTarget("linux", "arm64")).toEqual({
			os: "linux",
			arch: "arm64",
		});
	});
	it("marks Odin unsupported on Windows ARM64", () => {
		const manifest = createNativeDevkitManifest({ productVersion: "2.0.3-beta.0", target: { os: "win", arch: "arm64" } });
		expect(manifest.layout.sdks.odin.supported).toBe(false);
		expect(odinReleaseForTarget(manifest.target).assetName).toBeNull();
	});
	it.each([
		{ os: "macos", arch: "arm64", tag: "dev-2026-07a", asset: "odin-macos-arm64-dev-2026-07a.tar.gz" },
		{ os: "macos", arch: "x64", tag: "dev-2026-07a", asset: "odin-macos-amd64-dev-2026-07a.tar.gz" },
		{ os: "linux", arch: "arm64", tag: "dev-2026-12a", asset: "odin-linux-arm64-dev-2026-12a-christmas.tar.gz" },
		{ os: "linux", arch: "x64", tag: "dev-2026-12a", asset: "odin-linux-amd64-dev-2026-12a-christmas.tar.gz" },
		{ os: "win", arch: "x64", tag: "dev-2026-12a", asset: "odin-windows-amd64-dev-2026-12a-christmas.zip" },
	] as const)("matches the upstream Odin archive and devkit pin for $os-$arch", ({ os, arch, tag, asset }) => {
		const target = nativeDevkitTarget(os, arch);
		const manifest = createNativeDevkitManifest({ productVersion: "2.0.9", target });
		expect(odinReleaseForTarget(target)).toEqual({ version: tag, assetName: asset });
		expect(manifest.toolchains.odin.defaultVersion).toBe(tag);
		expect(manifest.layout.sdks.odin.supported).not.toBe(false);
	});
	it.each([
		{ os: "macos", arch: "arm64" },
		{ os: "macos", arch: "x64" },
		{ os: "linux", arch: "arm64" },
		{ os: "linux", arch: "x64" },
		{ os: "win", arch: "arm64" },
		{ os: "win", arch: "x64" },
	] as const)("declares the unattended installer for $os-$arch", (target) => {
		const manifest = createNativeDevkitManifest({ productVersion: "2.0.8-beta.0", target });
		expect(manifest.layout.runtime.headlessInstaller).toBe(
			target.os === "win" ? "headless-installer.exe" : "headless-installer",
		);
	});

	for (const { target, expected } of targets) {
		it(`declares exact ${target.os}-${target.arch} runtime paths`, () => {
			const manifest = createNativeDevkitManifest({
				productVersion: "2.0.0",
				target,
			});
			expect(manifest.target).toEqual(target);
			expect(manifest.layout.runtime).toMatchObject(expected);
		});
	}

	it("owns JS module exports and all native SDK build contracts", () => {
		const manifest = createNativeDevkitManifest({
			productVersion: "2.0.0",
			target: { os: "macos", arch: "x64" },
		});

		expect(manifest.layout.sdks.javascript.exports).toEqual(
			ELECTROBUN_JAVASCRIPT_SDK_EXPORTS,
		);
		expect(manifest.layout.sdks.javascript.exports["./main/browser-window"]).toBe(
			"api/sdks/main/entries/browser-window.ts",
		);
		expect(manifest.layout.sdks.zig.entrypoint).toBe(
			"zig-sdk/electrobun.zig",
		);
		expect(manifest.layout.sdks.rust.manifest).toBe(
			"rust-sdk/Cargo.toml",
		);
		expect(manifest.layout.sdks.go).toEqual({
			root: "go-sdk",
			manifest: "go-sdk/go.mod",
			module: ELECTROBUN_GO_SDK_MODULE,
		});
		expect(manifest.layout.sdks.odin).toMatchObject({
			entrypoint: "odin-sdk/electrobun/electrobun.odin",
			collection: "odin-sdk",
			collectionName: "electrobun_sdk",
		});
	});

	it("matches the checked-in Go SDK module and default toolchain", () => {
		const manifest = createNativeDevkitManifest({
			productVersion: "2.0.0",
			target: { os: "macos", arch: "arm64" },
		});
		const goMod = readFileSync(
			join(import.meta.dirname, "../sdks/go/go.mod"),
			"utf8",
		);
		const module = goMod.match(/^[\t ]*module[\t ]+([^\s]+)[\t ]*$/m)?.[1];
		const language = goMod.match(
			/^[\t ]*go[\t ]+(\d+)\.(\d+)(?:\.(\d+))?[\t ]*$/m,
		);
		expect(module).toBe(ELECTROBUN_GO_SDK_MODULE);
		expect(language).toBeDefined();
		const [baselineMajor = 0, baselineMinor = 0, baselinePatch = 0] = language!
			.slice(1)
			.map((part) => Number(part ?? "0"));
		const [compilerMajor = 0, compilerMinor = 0, compilerPatch = 0] =
			manifest.toolchains.go.defaultVersion
				.match(/^(\d+)\.(\d+)\.(\d+)/)!
				.slice(1)
				.map(Number);
		expect(
			baselineMajor < compilerMajor ||
				(baselineMajor === compilerMajor && baselineMinor < compilerMinor) ||
				(baselineMajor === compilerMajor &&
					baselineMinor === compilerMinor &&
					baselinePatch <= compilerPatch),
		).toBe(true);
	});

	it("uses only portable, core-root-relative paths", () => {
		const manifest = createNativeDevkitManifest({
			productVersion: "2.0.0",
			target: { os: "win", arch: "x64" },
		});

		for (const path of manifestPaths(manifest)) {
			expect(path).not.toStartWith("/");
			expect(path).not.toContain("\\");
			expect(path.split("/")).not.toContain("..");
		}
	});

	it("serializes deterministic, newline-terminated JSON", () => {
		const manifest = createNativeDevkitManifest({
			productVersion: "2.0.0",
			target: { os: "linux", arch: "arm64" },
		});
		const serialized = serializeNativeDevkitManifest(manifest);

		expect(serialized.endsWith("\n")).toBe(true);
		expect(JSON.parse(serialized)).toEqual(manifest);
		expect(serializeNativeDevkitManifest(manifest)).toBe(serialized);
	});
});
