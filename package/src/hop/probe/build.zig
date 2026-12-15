const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const pure = b.option(bool, "pure", "Build the standalone JIT control") orelse false;
    const root = b.createModule(.{ .root_source_file = b.path(if (pure) "pure.zig" else "main.zig"), .target = target, .optimize = optimize, .link_libc = true, .strip = true });
    const exe = b.addExecutable(.{ .name = if (pure) "pure" else "hop-zwasm", .root_module = root });
    const zw = b.dependency("zwasm", .{ .target = target, .optimize = optimize, .wasi = @as(enum { none }, .none), .engine = if (pure) @as(enum { interp, both }, .both) else .interp });
    root.addImport("zwasm", zw.module("zwasm"));
    b.installArtifact(exe);
}
