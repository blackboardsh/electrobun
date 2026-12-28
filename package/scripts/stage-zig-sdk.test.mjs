import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { cpSync, existsSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { project, shaders } from "./stage-zig-sdk-fixture.mjs";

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
