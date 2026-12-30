const std = @import("std");
const builtin = @import("builtin");
const relaunch = @import("relaunch");
const arguments = @import("arguments.zig");
const automation = @import("automation.zig");
const cottontail_environment = @import("cottontail_environment.zig");
const linux_dependencies = @import("linux_dependencies.zig");
const uninstall = @import("uninstall.zig");
const windows_spawn = @import("windows_spawn.zig");
const windows_stdio = @import("windows_stdio.zig");
const windows_process_identity = @import("windows_process_identity.zig");
const launcher_pid_environment_variable = "ELECTROBUN_LAUNCHER_PID";
// Signal handlers use the POSIX libc ABI and Zig's target-specific signal values.
const c = if (builtin.os.tag == .windows) struct {} else struct {
    const SignalHandler = ?*const fn (c_int) callconv(.c) void;
    const SIGINT: c_int = @backingInt(std.c.SIG.INT);
    const SIGTERM: c_int = @backingInt(std.c.SIG.TERM);
    const SIGHUP: c_int = @backingInt(std.c.SIG.HUP);
    const SIGALRM: c_int = @backingInt(std.c.SIG.ALRM);
    const SIGKILL: c_int = @backingInt(std.c.SIG.KILL);
    const alarm = std.c.alarm;
    const getpid = std.c.getpid;
    extern "c" fn signal(sig: c_int, handler: SignalHandler) SignalHandler;
    extern "c" fn kill(pid: std.c.pid_t, sig: c_int) c_int;
};

var child_pid: if (builtin.os.tag == .windows) void else std.process.Child.Id = if (builtin.os.tag == .windows) {} else 0;
var should_exit: bool = false;
var sigint_count: u32 = 0;

// Windows-specific imports for production builds (GUI subsystem with hidden console)
const windows_imports = if (builtin.os.tag == .windows) struct {
    const win = std.os.windows;
    const BOOL = win.BOOL;
    const DWORD = win.DWORD;
    const HANDLE = win.HANDLE;
    const LPWSTR = win.LPWSTR;
    const LPVOID = win.LPVOID;

    const PROCESS_INFORMATION = extern struct {
        hProcess: HANDLE,
        hThread: HANDLE,
        dwProcessId: DWORD,
        dwThreadId: DWORD,
    };

    const STARTUPINFOW = win.STARTUPINFOW;

    extern "kernel32" fn CreateProcessW(
        lpApplicationName: ?LPWSTR,
        lpCommandLine: ?LPWSTR,
        lpProcessAttributes: ?*anyopaque,
        lpThreadAttributes: ?*anyopaque,
        bInheritHandles: BOOL,
        dwCreationFlags: DWORD,
        lpEnvironment: ?LPVOID,
        lpCurrentDirectory: ?LPWSTR,
        lpStartupInfo: *STARTUPINFOW,
        lpProcessInformation: *PROCESS_INFORMATION,
    ) callconv(.winapi) BOOL;

    extern "kernel32" fn WaitForSingleObject(hHandle: HANDLE, dwMilliseconds: DWORD) callconv(.winapi) DWORD;
    extern "kernel32" fn GetExitCodeProcess(hProcess: HANDLE, lpExitCode: *DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) DWORD;

    // Console attachment for dev mode
    extern "kernel32" fn AttachConsole(dwProcessId: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn FreeConsole() callconv(.winapi) BOOL;
    extern "kernel32" fn GetStdHandle(nStdHandle: DWORD) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn SetStdHandle(nStdHandle: DWORD, hHandle: HANDLE) callconv(.winapi) BOOL;

    const ATTACH_PARENT_PROCESS: DWORD = 0xFFFFFFFF;
    const STD_OUTPUT_HANDLE: DWORD = 0xFFFFFFF5; // -11
    const STD_ERROR_HANDLE: DWORD = 0xFFFFFFF4; // -12
    const CREATE_NO_WINDOW: DWORD = 0x08000000;
    const CREATE_UNICODE_ENVIRONMENT: DWORD = 0x00000400;
    const INFINITE: DWORD = 0xFFFFFFFF;
} else struct {};

fn launcherProcessId() u32 {
    return if (builtin.os.tag == .windows)
        windows_imports.GetCurrentProcessId()
    else
        @intCast(c.getpid());
}

fn isDevelopmentChannel(channel: []const u8) bool {
    return !uninstall.isBuildChannel(channel) or std.mem.eql(u8, channel, "dev");
}

const main_process_config = @import("main_process.zig");
const MainProcess = main_process_config.MainProcess;

fn uninstallPlatform() uninstall.Platform {
    return switch (builtin.os.tag) {
        .macos => .macos,
        .windows => .windows,
        .linux => .linux,
        else => @panic("Unsupported platform"),
    };
}

fn installedChannelRoot(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    exe_path: []const u8,
    metadata: *const uninstall.InstallMetadata,
) ![]u8 {
    const platform = uninstallPlatform();
    if (platform == .macos) {
        const app_data_base = try uninstall.appDataBase(allocator, .macos, .{
            .home = environ_map.get("HOME"),
        });
        defer allocator.free(app_data_base);
        return uninstall.macosChannelRootFromMetadata(
            allocator,
            io,
            app_data_base,
            metadata,
        );
    }

    const physical_exe_path = if (platform == .linux)
        try std.Io.Dir.realPathFileAbsoluteAlloc(io, exe_path, allocator)
    else
        null;
    defer if (physical_exe_path) |path| allocator.free(path);
    return uninstall.channelRootFromLauncherPath(
        allocator,
        platform,
        physical_exe_path orelse exe_path,
        metadata.identity(),
    );
}

const LaunchVersion = struct {
    channel_root: ?[]u8 = null,
    development: bool = false,
};

// Read once per launcher, before entering the relaunch loop. The install
// identity and the smaller runtime object have independent validation rules.
fn configureLaunchVersion(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *std.process.Environ.Map,
    exe_path: []const u8,
    exe_dir: []const u8,
    process: MainProcess,
) !LaunchVersion {
    // Never trust an inherited override. Only the launcher may attest which
    // physical install root contains (or, on macOS, owns) this app.
    _ = environ_map.swapRemove(uninstall.install_root_name_environment_variable);
    _ = environ_map.swapRemove(launcher_pid_environment_variable);
    const launcher_pid = try std.fmt.allocPrint(allocator, "{d}", .{launcherProcessId()});
    defer allocator.free(launcher_pid);
    try environ_map.put(launcher_pid_environment_variable, launcher_pid);

    if (process == .cottontail) try environ_map.put("COTTONTAIL_ELECTROBUN_DIST", exe_dir);
    const version_path = try uninstall.versionJsonPath(allocator, exe_dir);
    defer allocator.free(version_path);
    const version_json = std.Io.Dir.cwd().readFileAlloc(
        io,
        version_path,
        allocator,
        .limited(1024 * 1024),
    ) catch return .{};
    defer allocator.free(version_json);

    var result = LaunchVersion{
        .channel_root = try configureInstallRootEnv(allocator, io, environ_map, exe_path, version_json),
    };
    errdefer if (result.channel_root) |root| allocator.free(root);

    // readFileAlloc(.limited(n)) rejects files reaching n bytes.
    if (version_json.len >= 10 * 1024) return result;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, version_json, .{}) catch return result;
    defer parsed.deinit();
    if (parsed.value != .object) return result;
    if (parsed.value.object.get("channel")) |channel| {
        if (channel == .string) result.development = isDevelopmentChannel(channel.string);
    }
    if (process == .cottontail) try configureCottontailEnv(allocator, parsed.value, environ_map);
    return result;
}

fn configureInstallRootEnv(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *std.process.Environ.Map,
    exe_path: []const u8,
    version_json: []const u8,
) !?[]u8 {
    var metadata = uninstall.parseInstallMetadata(allocator, version_json) catch return null;
    defer metadata.deinit(allocator);

    const channel_root = installedChannelRoot(
        allocator,
        io,
        environ_map,
        exe_path,
        &metadata,
    ) catch null;
    const root_name = if (channel_root) |root| std.fs.path.basename(root) else metadata.channel;
    if (!uninstall.isSafeInstallRootName(root_name, uninstallPlatform())) {
        if (channel_root) |root| allocator.free(root);
        return null;
    }
    errdefer if (channel_root) |root| allocator.free(root);
    try environ_map.put(uninstall.install_root_name_environment_variable, root_name);
    return channel_root;
}

fn bootstrapLegacyInstallIfNeeded(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *std.process.Environ.Map,
    exe_dir: []const u8,
    channel_root: []const u8,
) !void {
    const platform = uninstallPlatform();
    const required = if (platform == .macos) blk: {
        const app_bundle_path = try std.fs.path.resolve(allocator, &.{ exe_dir, "../.." });
        defer allocator.free(app_bundle_path);
        break :blk try uninstall.macosBootstrapRequired(allocator, io, channel_root, app_bundle_path);
    } else try uninstall.bootstrapRequired(allocator, io, channel_root, platform);
    if (!required) return;

    const bundled_manager = try std.fs.path.join(
        allocator,
        // Hutch embeds the native extractor under this extensionless resource
        // name on every platform; the standalone installed manager differs.
        &.{ exe_dir, "..", "Resources", "uninstall" },
    );
    defer allocator.free(bundled_manager);
    var manager = try std.process.spawn(io, .{
        .argv = &.{ bundled_manager, "--bootstrap-install", channel_root, "--quiet" },
        .cwd = .{ .path = exe_dir },
        .environ_map = environ_map,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    const result = try manager.wait(io);
    switch (result) {
        .exited => |code| if (code != 0) return error.BootstrapInstallFailed,
        else => return error.BootstrapInstallFailed,
    }
}

/// Delegate the launcher's exact uninstall command to the installed,
/// channel-scoped manager before any application runtime is selected or started.
fn delegateUninstall(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *std.process.Environ.Map,
    exe_path: []const u8,
    request: uninstall.Request,
) !void {
    const platform = uninstallPlatform();
    const physical_linux_exe_path = if (platform == .linux)
        try std.Io.Dir.realPathFileAbsoluteAlloc(io, exe_path, allocator)
    else
        null;
    defer if (physical_linux_exe_path) |path| allocator.free(path);
    const delegation_exe_path = physical_linux_exe_path orelse exe_path;
    const exe_dir = std.fs.path.dirname(delegation_exe_path) orelse return error.InvalidExePath;
    const version_path = try uninstall.versionJsonPath(allocator, exe_dir);
    defer allocator.free(version_path);
    const version_json = try std.Io.Dir.cwd().readFileAlloc(
        io,
        version_path,
        allocator,
        .limited(1024 * 1024),
    );
    defer allocator.free(version_json);

    var metadata = try uninstall.parseInstallMetadata(allocator, version_json);
    defer metadata.deinit(allocator);

    const channel_root = try installedChannelRoot(
        allocator,
        io,
        environ_map,
        delegation_exe_path,
        &metadata,
    );
    defer allocator.free(channel_root);
    const manager_path = try std.fs.path.join(
        allocator,
        &.{ channel_root, uninstall.managerName(platform) },
    );
    defer allocator.free(manager_path);

    var argv: [4][]const u8 = undefined;
    argv[0] = manager_path;
    argv[1] = "--uninstall";
    var argv_len: usize = 2;
    if (request.quiet) {
        argv[argv_len] = "--quiet";
        argv_len += 1;
    }
    if (request.delete_data) {
        argv[argv_len] = "--delete-data";
        argv_len += 1;
    }

    var manager = try std.process.spawn(io, .{
        .argv = argv[0..argv_len],
        .cwd = .{ .path = channel_root },
        .environ_map = environ_map,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    // The Windows manager must stop every executable under app before it can
    // remove that directory. Do not make the in-app launcher wait and thereby
    // force the manager to terminate its own parent; successful spawn is the
    // delegation boundary, and the standalone manager owns completion.
    if (builtin.os.tag == .windows) return;

    const result = try manager.wait(io);
    switch (result) {
        .exited => |code| if (code != 0) std.process.exit(code),
        .signal => |signal| std.process.exit(@intCast(128 + @backingInt(signal))),
        else => std.process.exit(1),
    }
}

fn detectMainProcess(allocator: std.mem.Allocator, io: std.Io, exe_dir: []const u8) !main_process_config.Metadata {
    const build_path = std.fs.path.join(allocator, &.{ exe_dir, "..", "Resources", "build.json" }) catch return .{};
    defer allocator.free(build_path);

    const content = std.Io.Dir.cwd().readFileAlloc(io, build_path, allocator, .limited(1024 * 10)) catch return .{};
    defer allocator.free(content);

    return main_process_config.launchMetadata(allocator, content);
}

fn configureCottontailEnv(allocator: std.mem.Allocator, version: std.json.Value, env_map: *std.process.Environ.Map) !void {
    if (builtin.os.tag == .macos) {
        try cottontail_environment.configureMacosTemporaryRoot(allocator, env_map, version);
    }

    if (version.object.get("name")) |value| {
        if (value == .string) try env_map.put("COTTONTAIL_ELECTROBUN_NAME", value.string);
    }
    if (version.object.get("identifier")) |value| {
        if (value == .string) try env_map.put("COTTONTAIL_ELECTROBUN_IDENTIFIER", value.string);
    }
    if (version.object.get("channel")) |value| {
        if (value == .string and uninstall.isBuildChannel(value.string)) try env_map.put(
            "COTTONTAIL_ELECTROBUN_CHANNEL",
            value.string,
        );
    }
}

// SIGALRM handler - safety net timeout for hung shutdowns
fn alarmHandler(_: c_int) callconv(.c) void {
    // Timeout expired - app hung during shutdown. Kill entire process group.
    _ = c.kill(0, c.SIGKILL);
}

// Signal handler for graceful shutdown coordination
fn signalHandler(sig: c_int) callconv(.c) void {
    if (sig == c.SIGINT) {
        sigint_count += 1;
        if (sigint_count == 1) {
            // First Ctrl+C: The child process already received SIGINT from the
            // process group. It will run its graceful quit sequence.
            // Set a safety timeout in case the app hangs during shutdown.
            // No message here - the CLI prints the user-facing message.
            _ = c.alarm(10);
            return;
        } else {
            // Second Ctrl+C: force kill entire process group
            _ = c.alarm(0);
            _ = c.kill(0, c.SIGKILL);
            return;
        }
    }

    // For other signals (SIGTERM, SIGHUP), forward to child
    if (child_pid > 0) _ = c.kill(@intCast(child_pid), sig);

    if (sig == c.SIGTERM) {
        should_exit = true;
    }
}

// The portable root executable is a copy of the same launcher. Resolve
// bin only for a marked portable bundle, independent of the caller's cwd.
fn launcherRuntimeDirectory(allocator: std.mem.Allocator, io: std.Io, directory: []const u8) ![]const u8 {
    const version = try std.fs.path.join(allocator, &.{ directory, "Resources", "version.json" });
    defer allocator.free(version);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, version, allocator, .limited(1024 * 1024)) catch return directory;
    defer allocator.free(bytes);
    const parsed = std.json.parseFromSlice(struct { packageTarget: []const u8 }, allocator, bytes, .{ .ignore_unknown_fields = true }) catch return directory;
    defer parsed.deinit();
    if (!std.mem.eql(u8, parsed.value.packageTarget, "portable")) return directory;
    return std.fs.path.join(allocator, &.{ directory, "bin" });
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.gpa;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    const exe_path = try std.process.executablePathAlloc(io, arena_alloc);
    const directory = std.fs.path.dirname(exe_path) orelse return error.InvalidExePath;
    const exe_dir = if (builtin.os.tag == .windows) try launcherRuntimeDirectory(arena_alloc, io, directory) else directory;

    std.debug.print("Launcher starting on {s}...\n", .{@tagName(builtin.os.tag)});
    std.debug.print("Current directory: {s}\n", .{exe_dir});

    // Set up signal handlers (not on Windows)
    if (builtin.os.tag != .windows) {
        _ = c.signal(c.SIGINT, signalHandler);
        _ = c.signal(c.SIGTERM, signalHandler);
        _ = c.signal(c.SIGHUP, signalHandler);
        _ = c.signal(c.SIGALRM, alarmHandler);
    }

    const launcher_args = blk: {
        var args_list: std.ArrayList([]const u8) = .empty;
        var args_iterator = try std.process.Args.Iterator.initAllocator(init.minimal.args, arena_alloc);
        while (args_iterator.next()) |arg| {
            try args_list.append(arena_alloc, arg);
        }
        break :blk args_list.items;
    };

    if (try uninstall.parseRequest(launcher_args)) |request| {
        if (!std.mem.eql(u8, directory, exe_dir)) return error.UnmanagedPackage;
        try delegateUninstall(alloc, io, init.environ_map, exe_path, request);
        return;
    }

    const metadata = try detectMainProcess(arena_alloc, io, exe_dir);
    const main_process = metadata.process;

    // Platform-specific command prefix. Application arguments follow the native
    // binary or the runtime's script, without reinterpreting their contents.
    var command: []const []const u8 = undefined;

    switch (main_process) {
        .zig, .rust, .go, .odin => {
            const main_binary_name = if (builtin.os.tag == .windows) "main.exe" else "main";
            const main_binary_path = try std.fs.path.join(arena_alloc, &.{ exe_dir, main_binary_name });
            command = &[_][]const u8{main_binary_path};
        },
        .bun, .cottontail, .spark, .hop => {
            const main_script: ?[]const u8 = script: {
                if (metadata.bun_aot) break :script null;
                const spark = main_process == .spark or main_process == .hop;
                if (spark) {
                    const lib = try std.fs.path.join(arena_alloc, &.{ exe_dir, switch (builtin.os.tag) {
                        .windows => "spark-guest.dll",
                        .macos => "spark-guest.dylib",
                        else => "spark-guest.so",
                    } });
                    if (std.Io.Dir.accessAbsolute(io, lib, .{})) |_| {
                        break :script lib;
                    } else |err| if (err != error.FileNotFound) return err;
                }
                break :script try std.fs.path.join(arena_alloc, &.{ exe_dir, "..", "Resources", if (spark) "main.wasm" else "main.js" });
            };
            const runtime_name = switch (main_process) {
                .spark => if (builtin.os.tag == .windows) "spark.exe" else "spark",
                .hop => if (builtin.os.tag == .windows) "hop.exe" else "hop",
                .bun => if (builtin.os.tag == .windows) "bun.exe" else "bun",
                .cottontail => if (builtin.os.tag == .windows) "cottontail.exe" else "cottontail",
                else => unreachable,
            };
            const runtime_path = switch (builtin.os.tag) {
                .macos, .linux, .windows => try std.fs.path.join(arena_alloc, &.{ exe_dir, runtime_name }),
                else => @panic("Unsupported platform"),
            };
            if (main_script) |path| {
                const prefix = try arena_alloc.alloc([]const u8, metadata.bun_flags.len + 2);
                prefix[0] = runtime_path;
                @memcpy(prefix[1 .. prefix.len - 1], metadata.bun_flags);
                prefix[prefix.len - 1] = path;
                command = prefix;
            } else {
                command = &[_][]const u8{runtime_path};
            }
        },
    }
    const initial = try arguments.childArgv(
        arena_alloc,
        command,
        launcher_args,
        builtin.os.tag == .linux,
    );

    // Child processes inherit the launcher's environment plus our overrides.
    const env_map = init.environ_map;
    // The child starts in the binary directory. Keep its caller's actual
    // working directory for relative document paths on secondary launches.
    // Never forward an override inherited from a previous launcher.
    _ = env_map.swapRemove("ELECTROBUN_LAUNCH_CWD");
    if (std.process.currentPathAlloc(io, arena_alloc)) |cwd| {
        try env_map.put("ELECTROBUN_LAUNCH_CWD", cwd);
    } else |_| {}
    // Use the freeing allocator so metadata and parsed strings are gone
    // before the first child starts. Only the selected root survives.
    const version = try configureLaunchVersion(alloc, io, env_map, exe_path, exe_dir, main_process);
    defer if (version.channel_root) |root| alloc.free(root);

    // Handle platform-specific environment setup
    if (builtin.os.tag == .linux) {
        // WebKitGTK automation is disabled unless WebKitWebDriver launches the
        // app with the exact `--automation` flag. Keep the marker private to the
        // child process so the application's own argument contract is unchanged.
        if (automation.requested(launcher_args)) {
            try env_map.put(automation.environment_variable, "1");

            // WebKitWebDriver supplies this endpoint for WebKitGTK. Shield it
            // while Cottontail/Bun initializes its own JavaScriptCore runtime,
            // then let the native wrapper restore it immediately before WebKit
            // creates its context. Otherwise the main runtime claims the port.
            if (env_map.get(automation.inspector_server_environment_variable)) |server| {
                try env_map.put(
                    automation.private_inspector_server_environment_variable,
                    server,
                );
                _ = env_map.swapRemove(automation.inspector_server_environment_variable);
            }
        }

        // Check for CEF libraries that need LD_PRELOAD
        const cef_lib_path = try std.fs.path.join(arena_alloc, &.{ exe_dir, "libcef.so" });
        const swiftshader_lib_path = try std.fs.path.join(arena_alloc, &.{ exe_dir, "libvk_swiftshader.so" });

        // Set LD_LIBRARY_PATH to include current directory
        if (env_map.get("LD_LIBRARY_PATH")) |existing_ld_path| {
            const new_ld_path = try std.fmt.allocPrint(arena_alloc, "{s}:{s}", .{ exe_dir, existing_ld_path });
            try env_map.put("LD_LIBRARY_PATH", new_ld_path);
        } else {
            try env_map.put("LD_LIBRARY_PATH", exe_dir);
        }

        // Check if CEF libraries exist and set LD_PRELOAD if needed
        const cef_exists = blk: {
            std.Io.Dir.accessAbsolute(io, cef_lib_path, .{}) catch {
                break :blk false;
            };
            break :blk true;
        };
        const swiftshader_exists = blk: {
            std.Io.Dir.accessAbsolute(io, swiftshader_lib_path, .{}) catch {
                break :blk false;
            };
            break :blk true;
        };

        if (cef_exists or swiftshader_exists) {
            var preload_libs: std.ArrayList([]const u8) = .empty;
            if (cef_exists) try preload_libs.append(arena_alloc, "./libcef.so");
            if (swiftshader_exists) try preload_libs.append(arena_alloc, "./libvk_swiftshader.so");

            const ld_preload = try std.mem.join(arena_alloc, ":", preload_libs.items);
            try env_map.put("LD_PRELOAD", ld_preload);
            std.debug.print("Setting LD_PRELOAD: {s}\n", .{ld_preload});
        }
    }
    if (builtin.os.tag == .linux or builtin.os.tag == .windows) {
        try env_map.put("ICU_DATA", exe_dir);
    }

    // Check if console mode is forced via environment variable
    const force_console = if (env_map.get("ELECTROBUN_CONSOLE")) |val|
        std.mem.eql(u8, val, "1")
    else
        false;

    const is_dev_build = force_console or version.development;
    if (force_console) {
        std.debug.print("Console mode forced via ELECTROBUN_CONSOLE=1\n", .{});
    } else if (is_dev_build) {
        std.debug.print("Dev build detected - console output enabled\n", .{});
    }

    // A v1 updater can place the v2 payload but cannot create v2's standalone
    // manager, manifest, or OS integration. Repair those records on the first
    // managed v2 launch; failure is non-fatal and is retried next launch.
    if (!version.development) if (version.channel_root) |channel_root| {
        bootstrapLegacyInstallIfNeeded(
            arena_alloc,
            io,
            env_map,
            exe_dir,
            channel_root,
        ) catch |err| std.debug.print(
            "Warning: could not bootstrap v2 install records: {}\n",
            .{err},
        );
    };

    // Relaunch arguments are already application data. Reuse the same command
    // prefix without parsing uninstall or automation flags a second time.
    const units = if (builtin.os.tag == .windows)
        try std.unicode.calcWtf16LeLen(try windows_spawn.commandLine(arena_alloc, command))
    else
        0;
    var next: ?[]u8 = null;
    while (true) {
        var cycle = std.heap.ArenaAllocator.init(alloc);
        defer cycle.deinit();
        const payload = next;
        defer if (payload) |data| alloc.free(data);
        const argv = if (payload) |data|
            try relaunch.decode(cycle.allocator(), data, command, units)
        else
            initial;
        _ = env_map.swapRemove(relaunch.key);
        const ticket = relaunch.Ticket.issue(cycle.allocator(), io, env_map, launcherProcessId(), units) catch null;
        defer if (ticket) |channel| channel.close();
        const child = try spawnAndWait(init, cycle.allocator(), exe_dir, env_map, argv, is_dev_build, metadata.paired);
        if (child.code == 0) return;
        if (child.code == relaunch.exit_code and !should_exit and sigint_count == 0) {
            if (ticket) |channel| {
                next = channel.receive(alloc, io, child.pid) catch null;
                if (next != null) continue;
            }
        }
        // A matching exit code alone must still be visible to the caller.
        if (ticket) |channel| channel.close();
        if (builtin.os.tag == .windows) windows_process_identity.exit(child.code);
        std.process.exit(@intCast(child.code));
    }
}

const ChildExit = struct { pid: u32, code: u32 };

fn spawnAndWait(
    init: std.process.Init,
    arena_alloc: std.mem.Allocator,
    exe_dir: []const u8,
    env_map: *std.process.Environ.Map,
    argv: []const []const u8,
    is_dev_build: bool,
    paired: bool,
) !ChildExit {
    const io = init.io;
    const alloc = init.gpa;
    // Never log application arguments.
    std.debug.print("Spawning: {s}\n", .{argv[0]});

    // Windows uses a strict stdio handle allowlist for both dev and packaged
    // launches. Packaged apps additionally suppress console creation.
    const use_gui_mode = builtin.os.tag == .windows and !is_dev_build;

    if (builtin.os.tag == .windows) {
        const win = windows_imports;
        const original_stdio = windows_stdio.capture();

        // Build command line (needs to be mutable for CreateProcessW)
        const cmd_line = try windows_spawn.commandLine(arena_alloc, argv);
        const cmd_line_w = try std.unicode.wtf8ToWtf16LeAllocZ(arena_alloc, cmd_line);

        // Convert current directory to UTF-16
        const cwd_w = try std.unicode.wtf8ToWtf16LeAllocZ(arena_alloc, exe_dir);

        const environment_block = try env_map.createWindowsBlock(arena_alloc, .{});
        const pi = blk: {
            var stdio = try windows_stdio.Context.init(arena_alloc, original_stdio);
            defer stdio.deinit();
            if (is_dev_build and win.AttachConsole(win.ATTACH_PARENT_PROCESS).toBool()) {
                try stdio.adoptAttachedConsole(original_stdio, windows_stdio.capture());
                std.debug.print("Attached to parent console\n", .{});
            }
            var si = try stdio.startupInfo();
            var process: win.PROCESS_INFORMATION = undefined;
            const flags = win.CREATE_UNICODE_ENVIRONMENT | windows_stdio.extended_startupinfo_present |
                @as(u32, if (use_gui_mode) win.CREATE_NO_WINDOW else 0);
            if (!win.CreateProcessW(
                null,
                @constCast(cmd_line_w.ptr),
                null,
                null,
                .TRUE, // Restricted by PROC_THREAD_ATTRIBUTE_HANDLE_LIST.
                flags,
                @ptrCast(@constCast(environment_block.slice.ptr)),
                @constCast(cwd_w.ptr),
                &si.startup,
                &process,
            ).toBool()) {
                std.debug.print("Failed to create process\n", .{});
                return error.SpawnFailed;
            }
            break :blk process;
        };

        const identity = windows_process_identity.logSpawn(pi.hProcess);

        // Wait for the process to complete
        const wait_result = win.WaitForSingleObject(pi.hProcess, win.INFINITE);

        var exit_code: win.DWORD = 0;
        const has_exit_code = win.GetExitCodeProcess(pi.hProcess, &exit_code).toBool();
        if (wait_result == 0 and has_exit_code) {
            windows_process_identity.logExit(identity, exit_code);
        } else {
            windows_process_identity.logWaitError(identity);
        }

        _ = win.CloseHandle(pi.hProcess);
        _ = win.CloseHandle(pi.hThread);

        if (wait_result != 0 or !has_exit_code) return error.ChildWaitFailed;
        std.debug.print("Child process exited with code: {d}\n", .{exit_code});
        return .{ .pid = pi.dwProcessId, .code = exit_code };
    } else {
        const owner = @import("sidecar_owner.zig");
        if (paired) _ = env_map.swapRemove(owner.key);
        defer if (paired) {
            _ = env_map.swapRemove(owner.key);
        };
        // Keep the app usable if the optional companion is missing. Marked
        // runtimes reject helper starts without a verified inherited ticket.
        var session: ?owner.Session = if (paired) owner.Session.open(arena_alloc, io, exe_dir, env_map) catch null else null;
        errdefer if (session) |*s| s.deinit();
        // POSIX child processes inherit their caller's streams directly.
        var child_process = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = exe_dir },
            .environ_map = env_map,
            .stdin = .inherit,
            .stdout = .inherit,
            .stderr = .inherit,
            .inherit_files = if (session) |*s| &s.inherited else &.{},
        });
        child_pid = child_process.id.?;
        const pid: u32 = @intCast(child_pid);
        if (session) |*s| s.afterSpawn(child_pid);

        std.debug.print("Child process spawned with PID {d}\n", .{child_pid});

        // Wait for the subprocess to complete
        const waited = child_process.wait(io);
        child_pid = 0;
        if (session) |*s| s.deinit();
        session = null;
        const result = waited catch |err| {
            std.debug.print("Failed to wait for child process: {}\n", .{err});
            return error.ChildWaitFailed;
        };

        switch (result) {
            .exited => |code| {
                if (code != 0) {
                    std.debug.print("Child process exited with code: {d}\n", .{code});

                    if (builtin.os.tag == .linux and linux_dependencies.shouldDiagnoseChildExit(code)) {
                        if (std.fs.path.join(arena_alloc, &.{ exe_dir, "libNativeWrapper.so" })) |native_wrapper_path| {
                            _ = linux_dependencies.diagnoseNativeWrapperFailure(
                                alloc,
                                io,
                                init.minimal.environ,
                                native_wrapper_path,
                                env_map.get("LD_LIBRARY_PATH"),
                            ) catch false;
                        } else |_| {}
                    }
                }
                return .{ .pid = pid, .code = code };
            },
            .signal => |sig| {
                const sig_value: u32 = @backingInt(sig);
                // Don't print on SIGINT/SIGTERM - these are expected during graceful shutdown
                if (builtin.os.tag != .windows and sig_value != c.SIGINT and sig_value != c.SIGTERM) {
                    std.debug.print("Child process terminated by signal: {d}\n", .{sig_value});
                }
                return .{ .pid = pid, .code = 128 + sig_value };
            },
            else => {
                std.debug.print("Child process terminated unexpectedly\n", .{});
                return .{ .pid = pid, .code = 1 };
            },
        }
    }
}

test "launcher treats only canonical release channels as packaged" {
    try std.testing.expect(!isDevelopmentChannel("stable"));
    try std.testing.expect(!isDevelopmentChannel("canary"));
    try std.testing.expect(isDevelopmentChannel("dev"));
    try std.testing.expect(isDevelopmentChannel("production"));
    try std.testing.expect(isDevelopmentChannel("nightly"));
}

// Keep the launcher metadata tests in one host binary.
test {
    _ = main_process_config;
    _ = cottontail_environment;
    _ = uninstall;
}

test "launcher version opens one snapshot across runtime and install decisions" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "bin");
    try tmp.dir.createDirPath(t.io, "Resources");
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(home);
    const bin = try tmp.dir.realPathFileAlloc(t.io, "bin", a);
    defer a.free(bin);
    const exe = try std.fs.path.join(a, &.{ bin, "launcher" });
    defer a.free(exe);

    // Count actual file opens while forwarding every operation to the real
    // filesystem, including the install root checks on the current platform.
    const Counter = struct {
        var opens: usize = 0;
        fn open(ctx: ?*anyopaque, dir: std.Io.Dir, path: []const u8, opts: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
            if (std.mem.eql(u8, std.fs.path.basename(path), "version.json")) opens += 1;
            return std.testing.io.vtable.dirOpenFile(ctx, dir, path, opts);
        }
    };
    var io = t.io;
    var vtable = io.vtable.*;
    vtable.dirOpenFile = Counter.open;
    io.vtable = &vtable;

    const valid = "{\"identifier\":\"dev.example.app\",\"name\":\"App\",\"channel\":\"dev\"}";
    const padded = try a.alloc(u8, 1024 * 1024);
    defer a.free(padded);
    @memset(padded, ' ');
    @memcpy(padded[0..valid.len], valid);
    const Case = struct {
        json: ?[]const u8,
        development: bool = false,
        install: bool = false,
        channel: ?[]const u8 = null,
    };
    for ([_]Case{
        .{ .json = null },
        .{ .json = "null" },
        .{ .json = "{invalid" },
        .{ .json = "{\"channel\":\"dev\"}", .development = true, .channel = "dev" },
        .{ .json = "{\"channel\":\"nightly\"}", .development = true },
        .{ .json = "{\"channel\":\"stable\"}", .channel = "stable" },
        .{ .json = padded[0 .. 10 * 1024 - 1], .development = true, .install = true, .channel = "dev" },
        .{ .json = padded[0 .. 10 * 1024], .install = true },
        .{ .json = padded[0 .. padded.len - 1], .install = true },
        .{ .json = padded },
    }) |case| {
        if (case.json) |json| try tmp.dir.writeFile(t.io, .{ .sub_path = "Resources/version.json", .data = json });
        for ([_]MainProcess{ .cottontail, .spark, .bun, .zig }) |process| {
            var env = std.process.Environ.Map.init(a);
            defer env.deinit();
            try env.put("HOME", home);
            try env.put(uninstall.install_root_name_environment_variable, "untrusted");
            Counter.opens = 0;
            const result = try configureLaunchVersion(a, io, &env, exe, bin, process);
            defer if (result.channel_root) |root| a.free(root);
            try t.expectEqual(@as(usize, 1), Counter.opens);
            try t.expectEqual(case.development, result.development);
            try t.expect(env.get(launcher_pid_environment_variable) != null);
            const root = env.get(uninstall.install_root_name_environment_variable);
            if (case.install) try t.expectEqualStrings("dev", root.?) else try t.expect(root == null);
            const dist = env.get("COTTONTAIL_ELECTROBUN_DIST");
            if (process == .cottontail) try t.expectEqualStrings(bin, dist.?) else try t.expect(dist == null);
            const name = env.get("COTTONTAIL_ELECTROBUN_NAME");
            if (process == .cottontail and case.install and case.development) {
                try t.expectEqualStrings("App", name.?);
                try t.expectEqualStrings("dev.example.app", env.get("COTTONTAIL_ELECTROBUN_IDENTIFIER").?);
            } else try t.expect(name == null);
            const channel = env.get("COTTONTAIL_ELECTROBUN_CHANNEL");
            if (process == .cottontail and case.channel != null) {
                try t.expectEqualStrings(case.channel.?, channel.?);
            } else try t.expect(channel == null);
        }
    }
}
