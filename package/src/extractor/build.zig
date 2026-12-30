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
    const windows_console = b.option(
        bool,
        "windows-console",
        "Build the Windows extractor with a diagnostic console",
    ) orelse false;

    const macos_sdk = if (target.result.os.tag == .macos) blk: {
        const output = b.run(&.{ "xcrun", "--sdk", "macosx", "--show-sdk-path" });
        const path = std.mem.trim(u8, output, " \t\r\n");
        if (path.len == 0) @panic("xcrun returned an empty macOS SDK path");
        break :blk path;
    } else null;

    const windows_manifest = if (target.result.os.tag == .windows)
        b.path("extractor.manifest")
    else
        null;

    const exe = b.addExecutable(.{
        .name = "extractor",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            // Link with libc for chmod and other system calls
            .link_libc = true,
        }),
        .win32_manifest = windows_manifest,
    });

    if (target.result.os.tag == .macos) {
        exe.root_module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ macos_sdk.?, "usr", "lib" }) });
        exe.root_module.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{
            macos_sdk.?,
            "usr",
            "include",
        }) });
        exe.root_module.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{
            macos_sdk.?,
            "System",
            "Library",
            "Frameworks",
        }) });
        exe.root_module.addCSourceFile(.{
            .file = b.path("macos_uninstall_prompt.m"),
            .flags = &.{"-fobjc-arc"},
        });
        exe.root_module.linkFramework("AppKit", .{});
    }

    if (target.result.os.tag == .windows) {
        exe.root_module.addCSourceFile(.{ .file = b.path("windows_update_http.c"), .flags = &.{} });
        exe.root_module.addCSourceFile(.{
            .file = b.path("windows_uninstall_prompt.c"),
            .flags = &.{},
        });
        exe.root_module.linkSystemLibrary("comctl32", .{});

        // Installers are user-facing GUI executables. The console subsystem
        // both flashes a debug terminal and can keep the parent terminal tied
        // to the installer process. Keep an explicit opt-in for diagnostics.
        exe.subsystem = if (windows_console) .console else .windows;
        // Keep libc initialization for Zig's main with either PE subsystem.
        exe.entry = .{ .symbol_name = "mainCRTStartup" };
    }

    // Developer ID signing must be able to add LC_CODE_SIGNATURE without
    // overwriting __text in unsigned Intel Mach-O binaries.
    if (target.result.os.tag == .macos and target.result.cpu.arch == .x86_64) {
        exe.headerpad_size = 0x1000;
    }

    b.installArtifact(exe);

    // The unattended installer shares the archive reader and platform install
    // registration with the graphical extractor, but never enters its UI or
    // launch dispatch. Hutch embeds release configuration in this engine.
    const headless = b.addExecutable(.{
        .name = "headless-installer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("headless_installer.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .win32_manifest = windows_manifest,
    });
    const updater_protocol = b.createModule(.{
        .root_source_file = b.path("../core/updater_protocol.zig"),
        .target = target,
        .optimize = optimize,
    });
    headless.root_module.addImport("updater_protocol", updater_protocol);
    if (target.result.os.tag == .macos) {
        headless.root_module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ macos_sdk.?, "usr", "lib" }) });
        headless.root_module.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ macos_sdk.?, "usr", "include" }) });
        headless.root_module.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ macos_sdk.?, "System", "Library", "Frameworks" }) });
        headless.root_module.addCSourceFile(.{ .file = b.path("macos_uninstall_prompt.m"), .flags = &.{"-fobjc-arc"} });
        headless.root_module.linkFramework("AppKit", .{});
        if (target.result.cpu.arch == .x86_64) headless.headerpad_size = 0x1000;
    }
    if (target.result.os.tag == .windows) {
        headless.root_module.addCSourceFile(.{ .file = b.path("windows_update_http.c"), .flags = &.{} });
        headless.subsystem = .console;
        headless.entry = .{ .symbol_name = "mainCRTStartup" };
        headless.root_module.addCSourceFile(.{ .file = b.path("windows_uninstall_prompt.c"), .flags = &.{} });
        headless.root_module.linkSystemLibrary("comctl32", .{});
    }
    b.installArtifact(headless);

    // Manual previews exercise the platform installer renderer without an
    // application payload. The extractor handles this environment variable
    // before installer/uninstaller dispatch and returns success after the
    // terminal dialog is dismissed on every supported desktop platform.
    const installer_ui_preview = b.addRunArtifact(exe);
    installer_ui_preview.setEnvironmentVariable(
        "ELECTROBUN_INSTALLER_UI_PREVIEW",
        "all",
    );
    const installer_ui_preview_step = b.step(
        "installer-ui-preview",
        "Preview the successful installer UI",
    );
    installer_ui_preview_step.dependOn(&installer_ui_preview.step);

    const installer_ui_preview_error = b.addRunArtifact(exe);
    installer_ui_preview_error.setEnvironmentVariable(
        "ELECTROBUN_INSTALLER_UI_PREVIEW",
        "error",
    );
    const installer_ui_preview_error_step = b.step(
        "installer-ui-preview-error",
        "Preview the failed installer UI",
    );
    installer_ui_preview_error_step.dependOn(&installer_ui_preview_error.step);

    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    if (target.result.os.tag == .linux or target.result.os.tag == .windows) {
        const login = b.createModule(.{
            .root_source_file = b.path(if (target.result.os.tag == .windows) "../core/login_windows.zig" else "../core/login_linux.zig"),
            .target = target,
            .optimize = optimize,
        });
        for ([_]*std.Build.Step.Compile{ exe, unit_tests, headless }) |artifact| {
            artifact.root_module.addImport("login_item", login);
            if (target.result.os.tag == .windows) {
                artifact.root_module.addCSourceFile(.{ .file = b.path("windows_shortcut.c"), .flags = &.{} });
                artifact.root_module.linkSystemLibrary("advapi32", .{});
                artifact.root_module.linkSystemLibrary("ole32", .{});
                artifact.root_module.linkSystemLibrary("uuid", .{});
            }
        }
    }
    if (target.result.os.tag == .macos) {
        unit_tests.root_module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ macos_sdk.?, "usr", "lib" }) });
        unit_tests.root_module.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{
            macos_sdk.?,
            "usr",
            "include",
        }) });
        unit_tests.root_module.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{
            macos_sdk.?,
            "System",
            "Library",
            "Frameworks",
        }) });
        unit_tests.root_module.addCSourceFile(.{
            .file = b.path("macos_uninstall_prompt.m"),
            .flags = &.{"-fobjc-arc"},
        });
        unit_tests.root_module.linkFramework("AppKit", .{});
    }
    if (target.result.os.tag == .windows) {
        unit_tests.root_module.addCSourceFile(.{ .file = b.path("windows_update_http.c"), .flags = &.{} });
        // Build.TestOptions does not expose this field yet, but tests link the
        // same TaskDialog bridge and therefore need the same activation context.
        unit_tests.win32_manifest = windows_manifest;
        unit_tests.root_module.addCSourceFile(.{
            .file = b.path("windows_uninstall_prompt.c"),
            .flags = &.{},
        });
        unit_tests.root_module.linkSystemLibrary("comctl32", .{});
    }
    const run_unit_tests = b.addRunArtifact(unit_tests);
    // Persist compiler outputs without reusing a previous test execution.
    run_unit_tests.has_side_effects = true;

    const subsystem_parser_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("windows_subsystem_check.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const run_subsystem_parser_tests = b.addRunArtifact(subsystem_parser_tests);
    run_subsystem_parser_tests.has_side_effects = true;

    const linux_uninstall_prompt_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("linux_uninstall_prompt.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const run_linux_uninstall_prompt_tests = b.addRunArtifact(linux_uninstall_prompt_tests);
    run_linux_uninstall_prompt_tests.has_side_effects = true;

    const test_step = b.step("test", "Run extractor tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_subsystem_parser_tests.step);
    test_step.dependOn(&run_linux_uninstall_prompt_tests.step);

    const headless_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("headless_installer.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    headless_tests.root_module.addImport("updater_protocol", updater_protocol);
    const transport = b.createModule(.{ .root_source_file = b.path("../core/updater_transport.zig") });
    for ([_]*std.Build.Module{ exe.root_module, headless.root_module, unit_tests.root_module, headless_tests.root_module }) |module|
        module.addImport("updater_transport", transport);
    if (target.result.os.tag != .windows) {
        for ([_]*std.Build.Module{ exe.root_module, headless.root_module, unit_tests.root_module, headless_tests.root_module }) |module| {
            module.addCSourceFile(.{ .file = b.path("update_snapshot_space.c"), .flags = &.{} });
        }
    }
    if (target.result.os.tag == .macos) {
        headless_tests.root_module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ macos_sdk.?, "usr", "lib" }) });
        headless_tests.root_module.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ macos_sdk.?, "usr", "include" }) });
    }
    if (target.result.os.tag == .windows) {
        headless_tests.root_module.addCSourceFile(.{ .file = b.path("windows_update_http.c"), .flags = &.{} });
        const http_worker = b.addExecutable(.{ .name = "update-http-test-worker", .root_module = b.createModule(.{
            .root_source_file = b.path("update_http_test_worker.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }) });
        http_worker.root_module.addImport("updater_transport", transport);
        http_worker.root_module.addCSourceFile(.{ .file = b.path("windows_update_http.c"), .flags = &.{} });
        const options = b.addOptions();
        options.addOptionPath("worker_path", http_worker.getEmittedBin());
        if (target.result.cpu.arch == .aarch64) {
            const emulated_worker = b.addExecutable(.{ .name = "update-http-test-worker-x64", .root_module = b.createModule(.{
                .root_source_file = b.path("update_http_test_worker.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .cpu_model = .baseline, .os_tag = .windows, .abi = .gnu }),
                .optimize = optimize,
                .link_libc = true,
            }) });
            emulated_worker.root_module.addImport("updater_transport", b.createModule(.{ .root_source_file = b.path("../core/updater_transport.zig") }));
            emulated_worker.root_module.addCSourceFile(.{ .file = b.path("windows_update_http.c"), .flags = &.{} });
            // Spawn directly from the native test controller: Windows ARM64
            // supports x64 emulation even though Build.Run labels it foreign.
            options.addOptionPath("emulated_worker_path", emulated_worker.getEmittedBin());
        }
        unit_tests.root_module.addOptions("update_http_test_options", options);
        headless_tests.root_module.addOptions("update_http_test_options", options);
        const install_http_worker = b.addInstallArtifact(http_worker, .{});
        const build_http_worker = b.step("build-update-http-test-worker", "Build the isolated HTTP test worker for direct native/emulated execution");
        build_http_worker.dependOn(&install_http_worker.step);
        const https_smoke = b.addRunArtifact(http_worker);
        https_smoke.addArg("--update-http-https-smoke");
        https_smoke.has_side_effects = true;
        const https_step = b.step("test-update-http-https", "Exercise Windows updater worker against the public Kitchen HTTPS feed");
        https_step.dependOn(&https_smoke.step);
    }
    // Tests cover frontend/transaction helpers without invoking GUI bridges.
    const run_headless_tests = b.addRunArtifact(headless_tests);
    run_headless_tests.has_side_effects = true;
    test_step.dependOn(&run_headless_tests.step);

    if (target.result.os.tag == .windows) {
        const subsystem_checker = b.addExecutable(.{
            .name = "windows-subsystem-check",
            .root_module = b.createModule(.{
                .root_source_file = b.path("windows_subsystem_check.zig"),
                .target = b.graph.host,
                .optimize = optimize,
            }),
        });
        const run_subsystem_checker = b.addRunArtifact(subsystem_checker);
        run_subsystem_checker.has_side_effects = true;
        run_subsystem_checker.addArtifactArg(exe);
        run_subsystem_checker.addArg(if (windows_console) "3" else "2");
        test_step.dependOn(&run_subsystem_checker.step);
    }
}
