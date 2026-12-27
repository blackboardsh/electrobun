import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { stageZigSdk } from "./stage-zig-sdk.mjs";
import { generateSparkShaders, readRayFixture, stageSparkShaders } from "./stage-spark-shaders.mjs";

function project(t) {
	const root = mkdtempSync(join(tmpdir(), "electrobun sdk "));
	t.after(() => rmSync(root, { recursive: true, force: true }));
	const sdk = join(root, ".hutch/devkit/zig-sdk");
	const native = join(sdk, "spark-native");
	mkdirSync(native, { recursive: true });
	writeFileSync(join(native, "ui.inc"), "stale shader");
	stageZigSdk(fileURLToPath(new URL("../src", import.meta.url)), sdk);
	return { root, sdk, native, wgsl: join(sdk, "ui/render/ui.wgsl") };
}

const shaders = [
	["shader.py", "ui.inc"],
	["component_linux_shader.py", "component_linux_shader.inc"],
	["component_windows_shader.py", "component_windows_shader.inc"],
];

test("the projected Zig SDK contains the component host and all platform includes", (t) => {
	const { sdk, native, wgsl } = project(t);
	for (const file of ["electrobun.zig", "window_state.zig", "sidecar_rpc.zig", "ui/root.zig", "ui/host/frame_profile.zig",
		"spark-native/aot/component_vm.zig", "spark-native/aot/guest.zig"]) {
		assert.ok(existsSync(join(sdk, file)), file);
	}
	assert.ok(!existsSync(join(sdk, "sidecar-protocol-v1.json")));
	assert.match(readFileSync(wgsl, "utf8"), /fn vs_main/);
	const files = readdirSync(native);
	for (const file of ["component_build.zig", "component_presenter.zig", "component_device.zig", "component_vm.zig",
		"component_presenter.mm", "component_linux.cpp", "component_windows.cpp", "component_backdrop.h",
		...shaders.map(([script]) => script)]) assert.ok(files.includes(file), file);
	assert.ok(!files.some(file => /_test\.|\.inc$|\.wgsl$/.test(file)));
	for (const file of files.filter(name => /\.(h|cpp|mm)$/.test(name))) {
		const source = readFileSync(join(native, file), "utf8");
		for (const [, header] of source.matchAll(/^\s*#\s*include\s*"([^"]+)"/gm)) {
			assert.ok(files.includes(header) || shaders.some(([, out]) => out === header),
				`${file} needs ${header}`);
		}
	}
});

test("window persistence runs against the projected Zig SDK", { skip: !process.env.ZIG }, t => {
	const { root, sdk } = project(t);
	execFileSync(process.env.ZIG, ["test", "-lc", "--dep", "electrobun",
		"-Mroot=" + join(sdk, "window_state.zig"),
		"-Melectrobun=" + join(sdk, "electrobun.zig")], { cwd: root });
});

test("Kitchen's portable ray fixture matches local translation, rejects drift and stays outside the SDK", {
	skip: !process.env.NAGA,
}, t => {
	const { root, native, sdk } = project(t);
	const ray = join(root, "ray");
	mkdirSync(ray);
	for (const name of ["compile.py", "query.wgsl"]) {
		cpSync(new URL("../src/hop/native/ray/" + name, import.meta.url), join(ray, name));
	}
	const inputs = join(root, "headers");
	execFileSync(process.execPath, [fileURLToPath(new URL("./stage-spark-shaders.mjs", import.meta.url)), inputs]);
	const fixture = join(inputs, "ray-query.ts");
	const plain = join(root, "plain.ts");
	execFileSync(process.platform === "win32" ? "python" : "python3",
		[join(ray, "compile.py"), join(ray, "query.wgsl"), "--spark", plain]);
	assert.equal(readRayFixture(ray, fixture), readFileSync(plain, "utf8"));
	stageSparkShaders(sdk, inputs);
	assert.ok(!existsSync(join(native, "shaders", "ray-query.ts")));
	for (const path of [fixture, join(ray, "compile.py"), join(ray, "query.wgsl")]) {
		const before = readFileSync(path);
		writeFileSync(path, "changed", { flag: "a" });
		assert.throws(() => readRayFixture(ray, fixture), /Stale Spark ray fixture/);
		writeFileSync(path, before);
	}
});

test("portable SDK shaders match all three source generators, the UI and the archive", { skip: !process.env.NAGA }, t => {
	const { root, native, wgsl, sdk } = project(t);
	const inputs = join(root, "headers");
	generateSparkShaders(native, wgsl, inputs);
	const staged = stageSparkShaders(sdk, inputs);
	assert.equal(staged.length, 3);
	for (const [script, output] of shaders) {
		const file = join(inputs, output);
		const bytes = readFileSync(file);
		assert.ok(staged.includes("spark-native/shaders/" + output));
		assert.deepEqual(readFileSync(join(native, "shaders", output)), bytes);
		assert.match(bytes.toString(), /^\/\/ naga-cli 30\.0\.2 sha256 [a-f0-9]{64}\n/);
		for (const symbol of ["vs_main", "fs_main", "vs_fullscreen", "fs_backdrop"]) assert.ok(bytes.includes(symbol));
		for (const path of [file, join(native, script), wgsl]) {
			const before = readFileSync(path);
			writeFileSync(path, "changed", { flag: "a" });
			assert.throws(() => stageSparkShaders(sdk, inputs), /Stale GPU UI shader/);
			writeFileSync(path, before);
		}
	}
	rmSync(join(inputs, "ui.inc"));
	assert.throws(() => stageSparkShaders(sdk, inputs), /ui\.inc/);
});

// ZWASM_SRC points to the unmodified pinned dependency. Keep this check
// offline and isolate the package as well as its generated ARM64 source.
test("the projected Spark VM runs native guests and builds for Windows ARM64 without changing zwasm", {
	skip: !process.env.ZIG || !process.env.ZWASM_SRC,
}, (t) => {
	const { root, native } = project(t);
	const host = fileURLToPath(new URL("../src/hop/native", import.meta.url));
	cpSync(join(host, "build.zig.zon"), join(root, "build.zig.zon"));
	// The scratch copy gets the test root and its embedded guest. Neither
	// belongs in the published SDK. Both targets use the same pinned source.
	for (const file of ["component_vm_test.zig", "fixture/component-vm/fixture.wasm"]) {
		cpSync(join(host, file), join(native, file));
	}
	for (const file of ["build.zig", "build.zig.zon", "include", "src"]) {
		cpSync(join(process.env.ZWASM_SRC, file), join(root, "zwasm", file), { recursive: true });
	}
	const handler = join(root, "zwasm/src/platform/signal.zig");
	const original = readFileSync(handler, "utf8");
	writeFileSync(join(root, "build.zig"), `
const std = @import("std");
const spark = @import(".hutch/devkit/zig-sdk/spark-native/component_build.zig");
pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .windows, .abi = .gnu });
    const zw = b.dependency("zwasm", .{
        .target = target, .optimize = std.lang.Optimize.small,
        .wasi = @as(enum { none }, .none), .engine = @as(enum { interp }, .interp),
    });
    const vm = spark.componentVm(b, b.path(".hutch/devkit/zig-sdk/spark-native"), zw);
    const app = b.createModule(.{
        .root_source_file = b.path("guest.zig"), .target = target, .optimize = .small,
        .imports = &.{.{ .name = "component_vm", .module = vm }},
    });
    b.default_step.dependOn(&b.addTest(.{ .root_module = app }).step);

    const runtime = b.dependency("zwasm", .{
        .target = b.graph.host, .optimize = std.lang.Optimize.small,
        .wasi = @as(enum { none }, .none), .engine = @as(enum { both }, .both),
    });
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path(".hutch/devkit/zig-sdk/spark-native/component_vm_test.zig"),
        .target = b.graph.host, .optimize = .small, .link_libc = true,
        .imports = &.{.{ .name = "zwasm", .module = runtime.module("zwasm") }},
    }) });
    const run = b.addRunArtifact(tests);
    run.has_side_effects = true;
    b.default_step.dependOn(&run.step);
}
`);
	writeFileSync(join(root, "guest.zig"), `
const std = @import("std");
const Vm = @import("component_vm").Vm;
test "native component" {
    var vm = try Vm.init(std.testing.allocator, @embedFile(".hutch/devkit/zig-sdk/spark-native/fixture/component-vm/fixture.wasm"));
    defer vm.deinit();
    try std.testing.expect(!Vm.canTryJit());
    _ = try vm.call("__collect", &.{});
}
`);
	execFileSync(process.env.ZIG, ["build", "-j1"], { cwd: root });
	assert.equal(readFileSync(handler, "utf8"), original);
});

// Run with ZIG and NAGA set to absolute tool paths. This exercises the
// documented build helper without installing or launching an application.
test("type-check a component consumer using only its projected SDK", {
	skip: !process.env.ZIG || !process.env.NAGA,
}, (t) => {
	const { root, sdk } = project(t);
	writeFileSync(join(root, "build.zig"), `
const std = @import("std");
const presenter = @import(".hutch/devkit/zig-sdk/spark-native/component_build.zig");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const ui = b.createModule(.{
        .root_source_file = b.path(".hutch/devkit/zig-sdk/ui/root.zig"),
        .target = target, .optimize = .Debug, .link_libc = true,
    });
    const app = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target, .optimize = .Debug, .link_libc = true,
    });
    app.addImport("electrobun_ui", ui);
    presenter.add(b, app, ui, b.path(".hutch/devkit/zig-sdk/spark-native"));
    const check = b.addExecutable(.{ .name = "check", .root_module = app });
    b.default_step.dependOn(&check.step);
}
`);
	writeFileSync(join(root, "main.zig"), `
const ui = @import("electrobun_ui");
extern fn nativeView() *anyopaque;
pub fn main() !void {
    const thunder = @import("thunder_app");
    const Model = struct {
        count: ui.Signal(i64) = .init(0),
        pub const template = "<button>{count}</button>";
    };
    var state = Model{};
    const typed = try ui.electrobun.mountAppWithPresenter(Model, &state, .{
        .view = nativeView(), .components = true,
    }, thunder.attach);
    defer typed.destroy();
    const mounted = try thunder.mount(nativeView());
    defer mounted.destroy();
    {
        mounted.lock();
        defer mounted.unlock();
        _ = mounted.presentedFramesLocked();
        const doc: *ui.Ui = mounted.ui();
        try doc.setHtml("<div>Hello</div>");
    }
    mounted.requestFrame();
}
`);
	// First exercise the local generation path, then upgrade this same project
	// to the release SDK. The second build must work with no shader compiler.
	execFileSync(process.env.ZIG, ["build", "-j1"], { cwd: root });
	stageSparkShaders(sdk);
	const env = { ...process.env, NAGA: join(root, "unavailable-naga") };
	execFileSync(process.env.ZIG, ["build", "-j1"], { cwd: root, env });
});
