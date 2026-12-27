import { describe, expect, test } from "bun:test";
import example from "./fixtures/sidecars.json";
import { createSidecarManifest, planSidecars, validateSidecarManifest } from "./sidecars";
import type { ElectrobunConfig } from "./ElectrobunConfig";

type Build = NonNullable<ElectrobunConfig["build"]>;
type SidecarConfig = NonNullable<Build["sidecars"]>[string];
const target = "macos-arm64";
const build = {
	mainProcess: "spark",
	sidecars: {
		indexer: {
			mainProcess: "rust",
			root: "./workers/検索 index",
			rust: { manifest: "Cargo.toml", binary: "indexer" },
			launch: { allowArgs: true, env: ["INDEX_LANG"] },
		},
		parser: { mainProcess: "bun", bun: { entrypoint: "workers/parser.ts", minify: true } },
		converter: {
			binary: { "macos-arm64": "vendor/convert", "win-x64": "vendor/convert.exe" },
			files: ["./lib/codec.dylib"],
		},
	},
} satisfies Build;

describe("sidecar plans", () => {
	test("no helpers by default", () => {
		expect(Object.keys(planSidecars(undefined, target))).toHaveLength(0);
	});
	test("one target per invocation, independent roots, launch defaults and runtime options", () => {
		const plans = planSidecars(build.sidecars, target, true);
		expect(plans["indexer"]).toEqual({
			runtime: "rust", root: "workers/検索 index", files: [],
			launch: build.sidecars.indexer.launch, options: build.sidecars.indexer.rust,
		});
		expect(plans["parser"]).toEqual({
			runtime: "bun", root: ".", files: [], options: build.sidecars.parser.bun,
			launch: { allowArgs: false, env: [] },
		});
		expect(plans["converter"]).toEqual({
			runtime: "binary", root: ".", binary: "vendor/convert", files: ["lib/codec.dylib"],
			launch: { allowArgs: false, env: [] },
		});
		expect(planSidecars(build.sidecars, "win-x64", true)["converter"]).toMatchObject({
			binary: "vendor/convert.exe",
		});
	});

	test("headless source options and the legacy Hop alias", () => {
		const helpers = {
			old: { mainProcess: "hop", hop: { entrypoint: "old.wasm" } },
			worker: { mainProcess: "spark", spark: { entrypoint: "worker.ts" } },
			a: { mainProcess: "zig", zig: { version: "0.17.0" } },
			b: { mainProcess: "go", go: { package: "./src/go" } },
			c: { mainProcess: "odin", odin: { version: "dev-2026-10" } },
			d: { mainProcess: "cottontail", cottontail: { capabilities: ["compression"] } },
		} satisfies Record<string, SidecarConfig>;
		const plans = planSidecars(helpers, target);
		expect(plans["old"]).toMatchObject({ runtime: "spark", options: { entrypoint: "old.wasm" } });
		for (const [name, source] of Object.entries(helpers)) {
			if (source.mainProcess !== "hop") expect(plans[name]?.runtime).toBe(source.mainProcess);
		}
	});

	test("Windows helpers require executable names accepted by the supervisor", () => {
		expect(() => planSidecars({ worker: { binary: "tool" } }, "win-arm64")).toThrow(".exe");
		expect(() => validateSidecarManifest({ ...example, target: "win-x64" }, "win-x64")).toThrow(".exe");
		expect(planSidecars({ worker: { binary: "tool.EXE" } }, "win-x64")["worker"]).toMatchObject({ binary: "tool.EXE" });
	});

	test("requires a target map for multi-target builds", () => {
		const helpers = { tool: { binary: "my tool" } };
		expect(planSidecars(helpers, target)["tool"]).toMatchObject({ binary: "my tool" });
		expect(() => planSidecars(helpers, target, true)).toThrow("target map");
		expect(() => planSidecars(build.sidecars, "linux-arm64")).toThrow("converter.binary.linux-arm64");
	});

	test("rejects conflicting selectors at compile time and at runtime", () => {
		// @ts-expect-error A source-built entry cannot also supply a vendor binary.
		const mixed: SidecarConfig = { mainProcess: "bun", binary: "x" };
		// @ts-expect-error Options must match the selected runtime.
		const wrong: SidecarConfig = { mainProcess: "rust", zig: {} };
		// @ts-expect-error Headless Spark helpers ship Wasm only.
		const native: SidecarConfig = { mainProcess: "spark", spark: { optimize: "releaseFast" } };
		// @ts-expect-error A headless helper cannot provide desktop update controls.
		const controls: SidecarConfig = { mainProcess: "spark", spark: { managedUpdateControls: true } };
		// @ts-expect-error Keys combine a supported platform and architecture.
		const unknown: SidecarConfig = { binary: { "windows-x64": "a.exe" } };
		// @ts-expect-error The sidecar entrypoint must bundle to one file.
		const extra: SidecarConfig = { mainProcess: "bun", bun: { sourcemap: "external" } };
		// @ts-expect-error Hutch cannot produce bytecode for a Cottontail helper.
		const bytecode: SidecarConfig = { mainProcess: "cottontail", cottontail: { bytecode: true } };
		for (const tool of [mixed, wrong, native, controls, unknown, extra, bytecode]) {
			expect(() => planSidecars({ tool }, target)).toThrow();
		}
	});

	test("companion files cannot replace generated helper outputs", () => {
		for (const [mainProcess, file] of [
			["spark", "main.wasm"], ["hop", "./MAIN.WASM"], ["bun", "index.js"],
			["cottontail", "INDEX.js"], ["go", "Tool"],
		] as const) {
			expect(() => planSidecars({ tool: { mainProcess, files: [file] } }, target)).toThrow("Duplicate");
		}
		const windows = { tool: { mainProcess: "zig", files: ["tool.EXE"] } };
		expect(() => planSidecars(windows, "win-x64")).toThrow("Duplicate");
		expect(planSidecars(windows, target)["tool"]?.files).toEqual(["tool.EXE"]);
	});

	test("Go helpers select a package inside the worker module", () => {
		const worker = (pkg: string) => planSidecars({ tool: { mainProcess: "go", go: { package: pkg } } }, target);
		for (const pkg of [".", "./cmd/tool"]) {
			expect(worker(pkg)["tool"]).toMatchObject({ options: { package: pkg } });
		}
		for (const pkg of ["cmd/tool", "./", "./../tool", "./...", "./cmd//tool"]) {
			expect(() => worker(pkg)).toThrow("go.package");
		}
	});

	test("invalid options, traversal, ambiguous names and unsafe launch policies", () => {
		const binary = { binary: "vendor/tool" };
		for (const name of ["", "a/b", "../tool", "_runtimes", "__proto__", "CoN", "COM2"]) {
			expect(() => planSidecars({ [name]: binary }, target)).toThrow();
		}
		expect(() => planSidecars({ a: binary, A: binary }, target)).toThrow("duplicate");
		for (const tool of [
			null, {}, [], { mainProcess: "node" },
			{ mainProcess: "spark", spark: { view: "view.html" } },
			{ mainProcess: "spark", spark: { optimize: "releaseFast" } },
			{ mainProcess: "go", go: { package: "-o" } },
			{ mainProcess: "rust", rust: { binary: "../a" } },
			{ mainProcess: "zig", zig: { version: "latest" } },
			{ mainProcess: "bun", bun: { minify: "yes" } },
			{ mainProcess: "cottontail", cottontail: { capabilities: [42] } },
			{ binary: { [target]: "good", "linux-32": "bad" } },
			{ ...binary, root: "../outside" }, { ...binary, files: ["vendor/Tool"] },
			{ ...binary, files: ["aux.txt"] }, { ...binary, files: ["a", "A"] },
			{ ...binary, launch: { env: ["A=1"] } }, { ...binary, launch: { env: ["A", "a"] } },
			{ ...binary, launch: { allowArgs: 1 } }, { ...binary, launch: { shell: true } },
			...["", ".", "/a", "a/../x", "C:/bad", "a\\b", "a//b", "a\0b", "a. /b"].map(binary => ({ binary })),
		]) {
			expect(() => planSidecars({ tool }, target)).toThrow();
		}
	});
});

describe("sidecars.json", () => {
	const plans = planSidecars(build.sidecars, target);
	const artifacts = {
		indexer: { executable: "indexer/indexer" },
		parser: { executable: "_runtimes/bun", entrypoint: "parser/index.js" },
		converter: { executable: "converter/convert" },
	};

	test("the fixture contains only staged paths and declared launch policy", () => {
		expect(createSidecarManifest(target, {}, {})).toBeUndefined();
		const manifest = createSidecarManifest(target, plans, artifacts);
		expect(JSON.parse(JSON.stringify(manifest))).toEqual(example);
	});

	test("rejects missing and extra artifacts and an adapter overriding policy", () => {
		expect(() => createSidecarManifest(target, plans, {})).toThrow("Missing");
		expect(() => createSidecarManifest(target, {}, artifacts)).toThrow("Undeclared");
		const converter = { ...artifacts.converter, launch: { allowArgs: true, env: [] } };
		expect(() => createSidecarManifest(target, plans, { ...artifacts, converter })).toThrow("launch");
	});

	test("rejects wrong version, target and undeclared launch privileges", () => {
		expect(() => validateSidecarManifest(example, "win-arm64")).toThrow("target");
		expect(() => validateSidecarManifest({ ...example, schemaVersion: 2 }, target)).toThrow("version");
		const { parser, converter } = example.sidecars;
		for (const entry of [
			{ ...converter, executable: "parser/tool" }, { ...converter, executable: "converter/../tool" },
			{ ...converter, entrypoint: "converter/index.js" }, { ...converter, runtime: "unknown" },
			{ ...converter, launch: {} }, { ...converter, launch: { ...converter.launch, cwd: "/tmp" } },
			{ ...parser, executable: "parser/bun" }, { ...parser, entrypoint: "indexer/main" },
			{ ...parser, entrypoint: undefined },
		]) {
			const name = entry.runtime === "bun" ? "parser" : "converter";
			expect(() => validateSidecarManifest({ ...example, sidecars: { [name]: entry } }, target)).toThrow();
		}
	});
});
