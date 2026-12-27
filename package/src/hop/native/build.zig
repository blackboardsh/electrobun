const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // The sidecar runner has no desktop SDK, windowing or renderer dependency.
    const worker_only = b.option(bool, "worker-only", "Build only the headless Spark runner") orelse false;
    const with_worker = b.option(bool, "with-worker", "Also stage the headless Spark runner") orelse false;
    if (worker_only or with_worker) {
        const zw = b.dependency("zwasm", .{ .target = target, .optimize = optimize, .wasi = @as(enum { none }, .none), .engine = @as(enum { interp, both }, .interp) });
        const worker = b.addExecutable(.{
            .name = "spark-worker",
            .root_module = b.createModule(.{
                .root_source_file = b.path("worker.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{.{ .name = "zwasm", .module = zw.module("zwasm") }},
            }),
        });
        b.installArtifact(worker);
        if (worker_only) return;
    }
    const electrobun_sdk = b.option(
        []const u8,
        "electrobun-sdk",
        "Absolute path to the Electrobun Zig SDK projected by Hutch",
    ) orelse @panic("missing -Delectrobun-sdk; build this project through Hutch");

    const electrobun = b.createModule(.{
        .root_source_file = .{ .cwd_relative = electrobun_sdk },
        .target = target,
        .optimize = optimize,
    });

    // The Electrobun UI engine ships as source next to the SDK and is
    // compiled into the app, so unused parts of it are left out.
    const ui_root = b.option([]const u8, "ui", "UI root").?;
    const electrobun_ui = b.createModule(.{
        .root_source_file = .{ .cwd_relative = ui_root },
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    if (target.result.os.tag == .macos) {
        // Hutch passes an explicit target, so point Zig at the macOS SDK for
        // the system frameworks the UI engine uses (text, images, graphics).
        const sdk = b.option([]const u8, "macos-sdk", "macOS SDK path (defaults to xcrun --show-sdk-path)") orelse
            std.mem.trim(u8, b.run(&.{ "xcrun", "--show-sdk-path" }), " \n");
        electrobun_ui.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) });
        electrobun_ui.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
        for ([_][]const u8{ "CoreText", "CoreGraphics", "CoreFoundation", "ImageIO", "Metal", "Cocoa", "QuartzCore" }) |fw| {
            electrobun_ui.linkFramework(fw, .{});
        }
    }

    const thunder = b.option(bool, "bundle-thunder", "Include app-controlled Thunder scenes") orelse true;
    const aot = b.option(bool, "aot", "Load a precompiled Spark guest instead of interpreting Wasm") orelse false;
    const jit = b.option(bool, "hop-jit", "Experimental Hop JIT for Apple silicon") orelse false;
    if (jit and aot) @panic("Select one Spark runtime");
    if (jit and (!thunder or target.result.os.tag != .macos or target.result.cpu.arch != .aarch64))
        @panic("Hop JIT requires the macOS arm64 Thunder runner");
    const options = b.addOptions();
    options.addOption(bool, "aot", aot);
    options.addOption(bool, "jit", jit);
    options.addOption(bool, "thunder", thunder);
    const component_ui = b.option(bool, "component-ui", "Use the staged native UI presenter") orelse false;
    options.addOption(bool, "component_ui", component_ui);
    const exe = b.addExecutable(.{
        .name = if (aot) (if (thunder) "hop-fast" else "hop-ui-fast") else if (thunder) "hop" else "hop-ui",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "electrobun", .module = electrobun },
                .{ .name = "electrobun_ui", .module = electrobun_ui },
            },
        }),
    });

    exe.root_module.addOptions("hop_options", options);
    exe.root_module.addObjectFile(b.path("thunder.o"));
    if (component_ui) exe.root_module.addObjectFile(b.path("component.o"));
    if (target.result.os.tag == .windows) {
        for ([_][]const u8{ "user32", "gdi32", "shell32", "ole32", "uuid", "ws2_32" }) |lib|
            exe.root_module.linkSystemLibrary(lib, .{});
    }
    if (!aot) {
        const zw = b.dependency("zwasm", .{ .target = target, .optimize = optimize, .wasi = @as(enum { none }, .none), .engine = if (jit) @as(enum { interp, both }, .both) else .interp });
        exe.root_module.addImport("zwasm", zw.module("zwasm"));
    } else exe.root_module.strip = true;
    b.installArtifact(exe);
}
