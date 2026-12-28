//! Windows launch for an already validated, absolute sidecar executable.
//! Only the three child pipe ends may cross the process boundary.
const std = @import("std");
const win = std.os.windows;
const Handle = win.HANDLE;
const String = []const u8;

const StartupInfoEx = extern struct {
    startup: win.STARTUPINFOW,
    attributes: *anyopaque,
};
const PROC_THREAD_ATTRIBUTE_HANDLE_LIST = 0x00020002;
extern "kernel32" fn InitializeProcThreadAttributeList(?*anyopaque, u32, u32, *usize) callconv(.winapi) win.BOOL;
extern "kernel32" fn UpdateProcThreadAttribute(*anyopaque, u32, usize, *const anyopaque, usize, ?*anyopaque, ?*usize) callconv(.winapi) win.BOOL;
extern "kernel32" fn DeleteProcThreadAttributeList(*anyopaque) callconv(.winapi) void;
extern "kernel32" fn GetSystemWindowsDirectoryW([*]u16, u32) callconv(.winapi) u32;

pub fn systemRoot(a: std.mem.Allocator) ![]u8 {
    var buf: [win.MAX_PATH]u16 = undefined;
    const len = GetSystemWindowsDirectoryW(&buf, buf.len);
    if (len == 0) return error.MissingSystemRoot;
    if (len < buf.len) return std.unicode.wtf16LeToWtf8Alloc(a, buf[0..len]);

    // On insufficient space Windows reports the size including the terminator.
    const wide = try a.alloc(u16, len);
    defer a.free(wide);
    const written = GetSystemWindowsDirectoryW(wide.ptr, len);
    if (written == 0 or written >= len) return error.MissingSystemRoot;
    return std.unicode.wtf16LeToWtf8Alloc(a, wide[0..written]);
}

// CreateProcessW takes one mutable command line. argv[0] is an executable
// path. For subsequent CRT arguments double backslashes before literal quotes
// and before the closing delimiter, leaving all other runs untouched.
fn commandLine(a: std.mem.Allocator, argv: []const String) ![:0]u16 {
    if (std.mem.indexOfScalar(u8, argv[0], '"') != null) return error.InvalidPath;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(a);
    try line.print(a, "\"{s}\"", .{argv[0]});
    for (argv[1..]) |arg| {
        try line.appendSlice(a, " \"");
        var slashes: usize = 0;
        for (arg) |c| {
            if (c == '"') try line.appendNTimes(a, '\\', slashes + 1);
            try line.append(a, c);
            slashes = if (c == '\\') slashes + 1 else 0;
        }
        try line.appendNTimes(a, '\\', slashes);
        try line.append(a, '"');
    }
    return std.unicode.wtf8ToWtf16LeAllocZ(a, line.items);
}

fn pipe(t: *std.Io.Threaded, comptime input: bool) ![2]Handle {
    // Match Io.Threaded's pipe modes and the corresponding File.flags below.
    return t.windowsCreatePipe(.{
        .server = .{ .mode = .{ .IO = if (input) .SYNCHRONOUS_NONALERT else .ASYNCHRONOUS } },
        .client = .{ .attributes = .{ .INHERIT = true }, .mode = .{ .IO = .SYNCHRONOUS_NONALERT } },
        .inbound = !input,
        .outbound = input,
    });
}

// All transient buffers belong to the manifest's per-launch arena.
pub fn spawn(a: std.mem.Allocator, argv: []const String, env: *const std.process.Environ.Map, cwd: String) !std.process.Child {
    const path = try std.unicode.wtf8ToWtf16LeAllocZ(a, argv[0]);
    const cmd = try commandLine(a, argv);
    const dir = try std.unicode.wtf8ToWtf16LeAllocZ(a, cwd);
    const block = try env.createWindowsBlock(a, .{ .zig_progress_handle = win.INVALID_HANDLE_VALUE });

    var size: usize = 0;
    _ = InitializeProcThreadAttributeList(null, 1, 0, &size);
    if (size == 0) return error.AttributeListFailed;
    const storage = try a.alignedAlloc(u8, .of(usize), size);
    const attrs: *anyopaque = storage.ptr;
    if (!InitializeProcThreadAttributeList(attrs, 1, 0, &size).toBool()) return error.AttributeListFailed;
    defer DeleteProcThreadAttributeList(attrs);

    var t: std.Io.Threaded = .init_single_threaded;
    defer t.deinit();
    const input = try pipe(&t, true);
    defer win.CloseHandle(input[1]);
    errdefer win.CloseHandle(input[0]);
    const output = try pipe(&t, false);
    defer win.CloseHandle(output[1]);
    errdefer win.CloseHandle(output[0]);
    const errors = try pipe(&t, false);
    defer win.CloseHandle(errors[1]);
    errdefer win.CloseHandle(errors[0]);
    const handles = [_]Handle{ input[1], output[1], errors[1] };
    if (!UpdateProcThreadAttribute(attrs, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, &handles, @sizeOf(@TypeOf(handles)), null, null).toBool())
        return error.HandleListFailed;

    var startup: StartupInfoEx = .{
        .startup = std.mem.zeroInit(win.STARTUPINFOW, .{
            .cb = @sizeOf(StartupInfoEx),
            .dwFlags = win.STARTF_USESTDHANDLES,
            .hStdInput = input[1],
            .hStdOutput = output[1],
            .hStdError = errors[1],
        }),
        .attributes = attrs,
    };
    var info: win.PROCESS.INFORMATION = undefined;
    if (!win.kernel32.CreateProcessW(path, cmd, null, null, .TRUE, .{
        .extended_startupinfo_present = true,
        .create_unicode_environment = true,
        .create_suspended = true, // The supervisor resumes only after job assignment.
        .create_no_window = true,
    }, block.slice.ptr, dir, &startup.startup, &info).toBool()) {
        // Preserve the launch failures that the sidecar ABI distinguishes.
        return switch (win.GetLastError()) {
            .FILE_NOT_FOUND, .PATH_NOT_FOUND, .DIRECTORY => error.FileNotFound,
            .ACCESS_DENIED => error.AccessDenied,
            .INVALID_NAME => error.InvalidName,
            else => error.ProcessCreationFailed,
        };
    }
    return .{
        .id = info.hProcess,
        .request_resource_usage_statistics = false,
        .thread_handle = info.hThread,
        .stdin = .{ .handle = input[0], .flags = .{ .nonblocking = false } },
        .stdout = .{ .handle = output[0], .flags = .{ .nonblocking = true } },
        .stderr = .{ .handle = errors[0], .flags = .{ .nonblocking = true } },
    };
}

test "command line round trips quotes, backslashes, empty and Unicode arguments" {
    const a = std.testing.allocator;
    const args = [_]String{ "C:\\Test 📘\\app.exe", "", "a b", "x\\", "a\\\\\"b", "\"", "%PATH% & <>" };
    const cmd = try commandLine(a, &args);
    defer a.free(cmd);
    var it = try std.process.Args.Iterator.Windows.init(a, cmd);
    defer it.deinit();
    for (args) |arg| try std.testing.expectEqualStrings(arg, it.next().?);
    try std.testing.expect(it.next() == null);
}

extern "kernel32" fn PeekNamedPipe(Handle, ?*anyopaque, u32, ?*u32, ?*u32, ?*u32) callconv(.winapi) win.BOOL;

test "unrelated inheritable pipe reaches EOF while the suspended child is alive" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const exe = try std.process.executablePathAlloc(io, a);
    const env = std.process.Environ.Map.init(a);
    var t: std.Io.Threaded = .init_single_threaded;
    defer t.deinit();
    const unrelated = try pipe(&t, false);
    defer win.CloseHandle(unrelated[0]);
    var child = child: {
        defer win.CloseHandle(unrelated[1]);
        try std.testing.expect(PeekNamedPipe(unrelated[0], null, 0, null, null, null).toBool());
        break :child try spawn(a, &.{exe}, &env, std.fs.path.dirname(exe).?);
    };
    defer child.kill(io);
    // A leaked writer would make PeekNamedPipe succeed even with no data.
    try std.testing.expect(!PeekNamedPipe(unrelated[0], null, 0, null, null, null).toBool());
    try std.testing.expectEqual(win.Win32Error.BROKEN_PIPE, win.GetLastError());
}

test "unavailable executable retains its ABI error" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    const missing = try std.fs.path.join(a, &.{ cwd, "absent.exe" });
    const env = std.process.Environ.Map.init(a);
    try std.testing.expectError(error.FileNotFound, spawn(a, &.{missing}, &env, cwd));
}
