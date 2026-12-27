const std = @import("std");
const builtin = @import("builtin");

fn releaseTarget(b: *std.Build) std.Build.ResolvedTarget {
    var query = b.standardTargetOptionsQueryOnly(.{});
    const os_tag = query.os_tag orelse builtin.os.tag;
    if (os_tag == .macos and query.os_version_min == null) {
        query.os_tag = .macos;
        query.os_version_min = .{ .semver = .{ .major = 14, .minor = 0, .patch = 0 } };
    }
    return b.resolveTargetQuery(query);
}

pub fn build(b: *std.Build) void {
    const target = releaseTarget(b);
    const optimize = b.standardOptimizeOption(.{});

    const lib = b.addLibrary(.{
        .name = "ElectrobunCore",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });

    lib.root_module.addCSourceFile(.{ .file = b.path("updater_spawn.c"), .flags = &.{"-std=c11"} });

    b.installArtifact(lib);

    // Distribute alongside Core in the devkit. Only an app declaring
    // sidecars stages the supervisor into its executable directory.
    const helpers = b.addLibrary(.{
        .name = "ElectrobunSidecars",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("sidecar_abi.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    if (target.result.os.tag != .windows) helpers.root_module.addCSourceFile(.{ .file = b.path("sidecar_spawn.c"), .flags = &.{"-std=c11"} });
    if (target.result.os.tag != .windows) helpers.root_module.addCSourceFile(.{ .file = b.path("sidecar_owner.c"), .flags = &.{"-std=c11"} });
    b.installArtifact(helpers);

    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    unit_tests.root_module.addCSourceFile(.{ .file = b.path("updater_spawn.c"), .flags = &.{"-std=c11"} });

    if (target.result.os.tag == .windows) {
        lib.root_module.linkSystemLibrary("advapi32", .{});
        unit_tests.root_module.linkSystemLibrary("advapi32", .{});
    }
    const run_unit_tests = b.addRunArtifact(unit_tests);
    // Persist compiler outputs without reusing a previous test execution.
    run_unit_tests.has_side_effects = true;
    const test_step = b.step("test", "Run Electrobun core tests");
    test_step.dependOn(&run_unit_tests.step);

    // The fixture is test-only. Do not install a helper or link supervision
    // into applications that do not use it.
    const sidecar_fixture = b.addExecutable(.{
        .name = "sidecar-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("sidecar_fixture.zig"),
            .target = target,
            .optimize = .ReleaseSmall,
            .link_libc = true,
        }),
    });
    const sidecar_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("sidecar_abi.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    if (target.result.os.tag != .windows) sidecar_tests.root_module.addCSourceFile(.{ .file = b.path("sidecar_spawn.c"), .flags = &.{"-std=c11"} });
    if (target.result.os.tag != .windows) sidecar_tests.root_module.addCSourceFile(.{ .file = b.path("sidecar_owner.c"), .flags = &.{"-std=c11"} });
    const run_sidecars = b.addRunArtifact(sidecar_tests);
    run_sidecars.setCwd(sidecar_fixture.getEmittedBin().dirname());
    run_sidecars.setEnvironmentVariable("ELECTROBUN_SIDECAR_FIXTURE", b.fmt("sidecar-fixture{s}", .{target.result.exeFileExt()}));
    run_sidecars.has_side_effects = true;
    const sidecar_step = b.step("test-sidecars", "Exercise bounded sidecar I/O and cleanup with a real process");
    sidecar_step.dependOn(&run_sidecars.step);
    test_step.dependOn(sidecar_step);

    // Exercise the native queue, consent, delivery controls, encrypted spool,
    // and shared installation identity without building the framework or UI.
    const managed_services_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("insights.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const run_managed_services_tests = b.addRunArtifact(managed_services_tests);
    run_managed_services_tests.has_side_effects = true;
    const managed_services_step = b.step("test-managed-services", "Run native Insights and installation identity tests");
    managed_services_step.dependOn(&run_managed_services_tests.step);

    const updater_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("updater.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    updater_tests.root_module.addCSourceFile(.{ .file = b.path("updater_spawn.c"), .flags = &.{"-std=c11"} });
    const run_updater_tests = b.addRunArtifact(updater_tests);
    run_updater_tests.has_side_effects = true;
    const updater_step = b.step("test-updater", "Run native updater controller, transport, handoff, and result tests");
    updater_step.dependOn(&run_updater_tests.step);
}
