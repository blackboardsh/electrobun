const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const zw = b.dependency("zwasm", .{
        .target = target,
        .optimize = std.lang.Optimize.small,
        .wasi = @as(enum { none }, .none),
        .engine = @as(enum { interp }, .interp),
    });
    const meter = b.addExecutable(.{
        .name = "meter",
        .root_module = b.createModule(.{
            .root_source_file = b.path("meter.zig"),
            .target = target,
            .optimize = .small,
            .link_libc = true,
            .imports = &.{.{ .name = "zwasm", .module = zw.module("zwasm") }},
        }),
    });
    b.installArtifact(meter);
}
