import { describe, expect, test } from "bun:test";
import {
	formatWindowsBatchCommand,
	macosWrapperCompileFlags,
	posixWrapperOptimization,
	serializeNativeCompileFlags,
} from "./native-compile-flags";

describe("native compile flags", () => {
	test("keeps Linux and macOS wrapper debugging unoptimized", () => {
		expect(posixWrapperOptimization("debug")).toEqual([]);
		expect(posixWrapperOptimization("release")).toEqual(["-Os"]);
	});

	for (const arch of ["arm64", "x86_64"]) {
		test(`optimizes only release macOS wrappers for ${arch}`, () => {
			const targetFlags = ["-arch", arch, "-mmacosx-version-min=14.0"];
			const options = {
				targetFlags,
				cefInclude: "/checkout with spaces/cef",
				wgpuInclude: "/checkout with spaces/wgpu/include",
				sdkPath: "/SDKs/MacOSX.sdk",
			};
			const debug = macosWrapperCompileFlags({ ...options, channel: "debug" });
			const release = macosWrapperCompileFlags({ ...options, channel: "release" });
			expect(debug).toEqual([
				...targetFlags,
				"-fobjc-arc",
				"-fno-objc-msgsend-selector-stubs",
				`-I${options.cefInclude}`,
				`-I${options.wgpuInclude}`,
				"-std=c++20",
				"-isysroot",
				options.sdkPath,
			]);
			expect(release.filter((flag) => flag.startsWith("-O"))).toEqual(["-Os"]);
			expect(release.filter((flag) => flag !== "-Os")).toEqual(debug);
			expect(macosWrapperCompileFlags({
				...options, channel: "release", wgpuInclude: undefined,
			})).toEqual(release.filter((flag) => flag !== `-I${options.wgpuInclude}`));
		});
	}

	test("serializes macOS SDK and include paths one argument per line", () => {
		const flags = serializeNativeCompileFlags("macos", [
			"-std=c++20",
			"-fobjc-arc",
			"-I/checkout with spaces/package/vendors/cef",
			"-isysroot",
			"/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk",
		]);

		expect(flags).toBe(
			[
				"-std=c++20",
				"-fobjc-arc",
				"-I/checkout with spaces/package/vendors/cef",
				"-isysroot",
				"/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk",
				"",
			].join("\n"),
		);
	});

	test("preserves Linux pkg-config output and fallback defines", () => {
		const flags = serializeNativeCompileFlags("linux", [
			"-std=c++20",
			"-I/usr/include/webkitgtk-4.1",
			"-I/opt/electrobun/vendors/cef",
			"-DNO_APPINDICATOR",
		]);

		expect(flags.split("\n")).toEqual([
			"-std=c++20",
			"-I/usr/include/webkitgtk-4.1",
			"-I/opt/electrobun/vendors/cef",
			"-DNO_APPINDICATOR",
			"",
		]);
	});

	test("selects clang's CL parser for the real Windows MSVC flags", () => {
		const flags = serializeNativeCompileFlags("win", [
			"/EHsc",
			"/std:c++20",
			"/DNOMINMAX",
			"/IC:\\checkout with spaces\\vendors\\webview2",
		]);

		expect(flags.split("\n")).toEqual([
			"--driver-mode=cl",
			"/EHsc",
			"/std:c++20",
			"/DNOMINMAX",
			"/IC:\\checkout with spaces\\vendors\\webview2",
			"",
		]);
	});

	test("formats the same Windows arguments for a vcvars batch command", () => {
		expect(
			formatWindowsBatchCommand([
				"cl",
				"/c",
				"/std:c++20",
				"/IC:\\checkout with spaces\\vendors\\cef",
			]),
		).toBe(
			'cl /c /std:c++20 "/IC:\\checkout with spaces\\vendors\\cef"',
		);
	});

	test("rejects flags that would corrupt the line-oriented file", () => {
		expect(() =>
			serializeNativeCompileFlags("linux", ["-std=c++20", "-DBAD\nFLAG"]),
		).toThrow("must not contain newlines");
	});
});
