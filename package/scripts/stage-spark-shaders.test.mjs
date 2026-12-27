import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { cpSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { project, shaders } from "./stage-zig-sdk-fixture.mjs";
import { generateSparkShaders, readRayFixture, stageSparkShaders } from "./stage-spark-shaders.mjs";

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
	writeFileSync(join(inputs, "shader.spv.stamped"), "Vulkan runner only");
	stageSparkShaders(sdk, inputs);
	assert.ok(!existsSync(join(native, "shaders", "ray-query.ts")));
	assert.ok(!existsSync(join(native, "shaders", "shader.spv.stamped")));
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
