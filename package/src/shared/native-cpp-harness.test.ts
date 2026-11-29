import { expect, test } from "bun:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { compileNativeCppHarness } from "../../scripts/native-cpp-harness.mjs";

function withFixture(run: (paths: { root: string; source: string; executable: string }) => void) {
	const root = mkdtempSync(join(tmpdir(), "electrobun-cpp-compiler-contract-"));
	try { run({ root, source: join(root, "fixture.cpp"), executable: join(root, "fixture.exe") }); }
	finally { rmSync(root, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 }); }
}

function writePE(executable: string, arch: string) {
	const bytes = Buffer.alloc(70);
	bytes.writeUInt16LE(0x5a4d, 0);
	bytes.writeUInt32LE(64, 0x3c);
	bytes.writeUInt32LE(0x4550, 64);
	bytes.writeUInt16LE(arch === "arm64" ? 0xaa64 : 0x8664, 68);
	writeFileSync(executable, Uint8Array.from(bytes));
}

const environment = (arch: string) => ({ Path: "C:\\MSVC", INCLUDE: "include", LIB: "lib",
	VSCMD_ARG_TGT_ARCH: arch, ZIG_BINARY: "must-not-select-zig-on-windows" });
const banner = (arch: string) => ({ status: 2, stdout: "",
	stderr: `Microsoft (R) C/C++ Optimizing Compiler Version 19.51.36260 for ${arch}\n` });

for (const arch of ["x64", "arm64"] as const) {
	test(`native C++ harness compiles and checks a ${arch} Windows executable with MSVC`, () => withFixture(paths => {
		let compiles = 0;
		compileNativeCppHarness({ ...paths, platform: "win32", arch, env: environment(arch) }, {
			spawn(command, args, options) {
				expect(command).toBe("cl.exe");
				if (args[0] === "/Bv") return banner(arch);
				compiles++;
				expect(options.env["VSCMD_ARG_TGT_ARCH"]).toBe(arch);
				expect(options.cwd).toBe(paths.root);
				expect(options.timeout).toBe(180_000);
				expect(args).toContain(paths.source);
				expect(args).toContain(`/Fo${join(paths.root, "native-harness.obj")}`);
				expect(args).toContain(`/Fe${paths.executable}`);
				writePE(paths.executable, arch);
				return { status: 0, stdout: "", stderr: "" };
			},
		});
		expect(compiles).toBe(1);
	}));

	test(`native C++ harness rejects a wrong-architecture executable for ${arch}`, () => withFixture(paths => {
		const wrong = arch === "arm64" ? "x64" : "arm64";
		expect(() => compileNativeCppHarness({ ...paths, platform: "win32", arch, env: environment(arch) }, {
			spawn(_command, args) {
				if (args[0] === "/Bv") return banner(arch);
				writePE(paths.executable, wrong);
				return { status: 0, stdout: "", stderr: "" };
			},
		})).toThrow(`Expected ${arch}, found ${wrong}`);
	}));
}

test("native C++ harness preserves compiler diagnostics and spawn failures", () => withFixture(paths => {
	for (const result of [{ status: 2, stdout: "fixture.cpp", stderr: "fatal error C1083" },
		{ error: Object.assign(new Error("compiler timed out"), { code: "ETIMEDOUT" }) }]) {
		expect(() => compileNativeCppHarness({ ...paths, platform: "win32", arch: "x64", env: environment("x64") }, {
			spawn: (_command, args) => args[0] === "/Bv" ? banner("x64") : result,
		})).toThrow("error" in result ? "ETIMEDOUT" : "fatal error C1083");
	}
}));

for (const platform of ["darwin", "linux"] as const) {
	test(`native C++ harness preserves ${platform} Zig selection and flags`, () => withFixture(paths => {
		for (const override of [undefined, join(paths.root, "custom-zig")]) {
			compileNativeCppHarness({ ...paths, platform, env: override ? { ZIG_BINARY: override } : {} }, {
				spawn(command, args, options) {
					expect(command).toBe(override ?? join(paths.root, "vendors/zig/zig"));
					expect(args).toEqual(["c++", "-std=c++17", "-O2", paths.source, "-o", paths.executable]);
					expect(options.timeout).toBe(120_000);
					expect(options.cwd).toBeUndefined();
					return { status: 0, stdout: "", stderr: "" };
				},
			});
		}
	}));
}
