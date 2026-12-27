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
    // zig build -Doptimize=Debug to enable debug mode
    const target = releaseTarget(b);
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "launcher",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            // Link libc for signal handling on Linux
            .link_libc = true,
        }),
    });

    const relaunch = b.createModule(.{
        .root_source_file = b.path("../core/relaunch.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    exe.root_module.addImport("relaunch", relaunch);

    // Developer ID signing must be able to add LC_CODE_SIGNATURE without
    // overwriting __text in unsigned Intel Mach-O binaries.
    if (target.result.os.tag == .macos and target.result.cpu.arch == .x86_64) {
        exe.headerpad_size = 0x1000;
    }

    // For production Windows builds, use GUI subsystem to hide console window
    // For dev builds (Debug mode), use default console subsystem for CLI interaction
    const is_windows = target.result.os.tag == .windows;
    const is_production = optimize != .debug;
    if (is_windows and is_production) {
        exe.subsystem = .windows;
        // Zig's libc entry point exports main; select its CRT startup even
        // though the packaged launcher intentionally has no console window.
        exe.entry = .{ .symbol_name = "mainCRTStartup" };
    }

    b.installArtifact(exe);

    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("linux_dependencies.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    // Persist compiler outputs without reusing a previous test execution.
    run_unit_tests.has_side_effects = true;

    const automation_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("automation.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const run_automation_tests = b.addRunArtifact(automation_tests);
    run_automation_tests.has_side_effects = true;

    const cottontail_environment_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("cottontail_environment.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const run_cottontail_environment_tests = b.addRunArtifact(cottontail_environment_tests);
    run_cottontail_environment_tests.has_side_effects = true;

    const arguments_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("arguments.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const run_arguments_tests = b.addRunArtifact(arguments_tests);
    run_arguments_tests.has_side_effects = true;

    const windows_spawn_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("windows_spawn.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const run_windows_spawn_tests = b.addRunArtifact(windows_spawn_tests);
    run_windows_spawn_tests.has_side_effects = true;

    const windows_stdio_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("windows_stdio.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const run_windows_stdio_tests = b.addRunArtifact(windows_stdio_tests);
    run_windows_stdio_tests.has_side_effects = true;

    const process_identity_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("windows_process_identity.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_process_identity_tests = b.addRunArtifact(process_identity_tests);
    run_process_identity_tests.has_side_effects = true;
    const identity_test_step = b.step("test:process-identity", "Test real launcher child identity and exit reporting");
    identity_test_step.dependOn(&run_process_identity_tests.step);

    const uninstall_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("uninstall.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const run_uninstall_tests = b.addRunArtifact(uninstall_tests);
    run_uninstall_tests.has_side_effects = true;

    const runtime_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("main_process.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const run_runtime_tests = b.addRunArtifact(runtime_tests);
    run_runtime_tests.has_side_effects = true;
    const test_step = b.step("test", "Run launcher tests");
    const relaunch_step = b.step("test:relaunch", "Verify one-shot argument handoff with a real launcher");
    const fixture = b.addExecutable(.{
        .name = "relaunch-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("relaunch_fixture.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    fixture.root_module.addImport("relaunch", relaunch);
    const bundle = b.addWriteFiles();
    const staged = bundle.addCopyFile(exe.getEmittedBin(), if (is_windows) "bin/launcher.exe" else "bin/launcher");
    _ = bundle.addCopyFile(fixture.getEmittedBin(), if (is_windows) "bin/main.exe" else "bin/main");
    _ = bundle.add("Resources/build.json", "{\"mainProcess\":\"zig\"}");
    _ = bundle.add("Resources/version.json", "{\"channel\":\"dev\"}");
    inline for (.{ "first", "exit-only" }, .{ 77, 217 }) |arg, expected| {
        const run = std.Build.Step.Run.create(b, "relaunch " ++ arg);
        run.addFileArg(staged);
        run.addArg(arg);
        run.expectExitCode(expected);
        run.expectStdErrMatch("Child process exited with code: 217");
        run.has_side_effects = true;
        relaunch_step.dependOn(&run.step);
    }
    test_step.dependOn(relaunch_step);
    test_step.dependOn(&run_runtime_tests.step);
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_automation_tests.step);
    test_step.dependOn(&run_cottontail_environment_tests.step);
    test_step.dependOn(&run_arguments_tests.step);
    test_step.dependOn(&run_windows_spawn_tests.step);
    test_step.dependOn(&run_windows_stdio_tests.step);
    test_step.dependOn(&run_process_identity_tests.step);
    test_step.dependOn(&run_uninstall_tests.step);
}
