//! A launcher's existing wait for its exact child is the restart barrier.
//! No polling, shell, new execution path or signal handler. A private mailbox
//! carries data only. Neither the exit code nor a flag alone requests restart.
const std = @import("std");
const builtin = @import("builtin");
const A = std.mem.Allocator;
const String = []const u8;
const win = builtin.os.tag == .windows;
const windows = std.os.windows;

pub const key = "ELECTROBUN_RELAUNCH_V1";
pub const exit_code = 217;
pub const max_bytes = 64 * 1024;
const size = max_bytes + 8;
const prefix = switch (builtin.os.tag) {
    .windows => "Local\\EB-",
    .linux => "/dev/shm/eb-",
    else => "/eb-",
};
const Name = [prefix.len + 26:0]u8;

fn nameFor(token: String) !Name {
    if (token.len != 26) return error.InvalidTicket;
    for (token) |c| if (!std.ascii.isHex(c)) return error.InvalidTicket;
    var name: Name = @splat(0);
    @memcpy(name[0..prefix.len], prefix);
    @memcpy(name[prefix.len..], token);
    return name;
}

// Count exactly the UTF-16 units appended by windows_spawn.commandLine.
// Each argument starts with space + quote and ends with a closing quote.
fn quotedUnits(arg: String) !usize {
    var units = 3 + try std.unicode.calcUtf16LeLen(arg);
    var slashes: usize = 0;
    for (arg) |c| {
        if (c == '\\') {
            slashes += 1;
            continue;
        }
        if (c == '"') units += slashes + 1;
        slashes = 0;
    }
    return units + slashes;
}

// All allocations here live in the caller's per-launch arena. Decode only
// JSON strings. Zig's default []u8 decoder also accepts arrays of integers.
pub fn decode(a: A, json: String, command: []const String, prefix_units: usize) ![]const String {
    if (json.len == 0 or json.len > max_bytes) return error.InvalidArguments;
    var scanner = std.json.Scanner.initCompleteInput(a, json);
    defer scanner.deinit();
    if (try scanner.next() != .array_begin) return error.InvalidArguments;
    var result: std.ArrayList(String) = .empty;
    try result.appendSlice(a, command);
    var units = prefix_units;
    while (true) switch (try scanner.nextAlloc(a, .alloc_if_needed)) {
        .array_end => break,
        inline .string, .allocated_string => |arg| {
            if (result.items.len - command.len >= 4096 or std.mem.indexOfScalar(u8, arg, 0) != null)
                return error.InvalidArguments;
            if (prefix_units != 0) {
                units += try quotedUnits(arg);
                if (units >= 32767) return error.InvalidArguments;
            }
            try result.append(a, arg);
        },
        else => return error.InvalidArguments,
    };
    if (try scanner.next() != .end_of_document) return error.InvalidArguments;
    return result.items;
}

const Windows = struct {
    const H = windows.HANDLE;
    extern "kernel32" fn CreateFileMappingA(H, ?*anyopaque, u32, u32, u32, [*:0]const u8) callconv(.winapi) ?H;
    extern "kernel32" fn OpenFileMappingA(u32, windows.BOOL, [*:0]const u8) callconv(.winapi) ?H;
    extern "kernel32" fn MapViewOfFile(H, u32, u32, u32, usize) callconv(.winapi) ?[*]u8;
    extern "kernel32" fn UnmapViewOfFile([*]u8) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn CloseHandle(H) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
    const write = 2;
    const read = 4;
};

const Posix = struct {
    extern "c" fn shm_open(name: [*:0]const u8, flags: c_int, ...) c_int;
    extern "c" fn shm_unlink(name: [*:0]const u8) c_int;

    // On Linux use the same tmpfs as shm_open without requiring librt on
    // older distributions. Never accept directory components from the host.
    fn open(name: *const Name, create: bool) !std.Io.File {
        const flags: std.c.O = .{
            .ACCMODE = if (create) .RDWR else .RDONLY,
            .CREAT = create,
            .EXCL = create,
        };
        const fd = if (builtin.os.tag == .linux)
            std.c.open(name, .{
                .ACCMODE = flags.ACCMODE,
                .CREAT = create,
                .EXCL = create,
                .NOFOLLOW = true,
                .CLOEXEC = true,
                .NONBLOCK = true,
            }, @as(c_uint, 0o600))
        else
            shm_open(name, @bitCast(flags), @as(c_uint, 0o600));
        if (fd < 0) return error.NoMailbox;
        return .{ .handle = fd, .flags = .{ .nonblocking = false } };
    }

    fn remove(name: *const Name) void {
        _ = if (builtin.os.tag == .linux) std.c.unlink(name) else shm_unlink(name);
    }
};

pub const Ticket = struct {
    name: Name,
    mapping: if (win) windows.HANDLE else void = undefined,

    /// Mint a fresh token per generation. No descriptor or mapping handle
    /// is inherited by the application or any of its descendants.
    pub fn issue(a: A, io: std.Io, env: *std.process.Environ.Map, pid: u32, prefix_units: usize) !Ticket {
        var random: [13]u8 = undefined;
        try io.randomSecure(&random);
        const token = std.fmt.bytesToHex(random, .lower);
        var ticket: Ticket = .{ .name = try nameFor(&token) };
        if (win) {
            // Pagefile-backed. No view is mapped until a restart is requested.
            ticket.mapping = Windows.CreateFileMappingA(windows.INVALID_HANDLE_VALUE, null, 4, 0, size, &ticket.name) orelse return error.NoMailbox;
            if (windows.GetLastError() == .ALREADY_EXISTS) {
                _ = Windows.CloseHandle(ticket.mapping);
                return error.NoMailbox;
            }
        }
        errdefer {
            if (win) _ = Windows.CloseHandle(ticket.mapping);
        }
        const value = try std.fmt.allocPrint(a, "{s}:{d}:{d}", .{ token, pid, prefix_units });
        defer a.free(value);
        try env.put(key, value);
        return ticket;
    }

    pub fn close(self: *const Ticket) void {
        if (win) {
            _ = Windows.CloseHandle(self.mapping);
        } else {
            Posix.remove(&self.name);
        }
    }

    /// Only called after the launcher has reaped its exact child.
    pub fn receive(self: *const Ticket, a: A, io: std.Io, pid: u32) ![]u8 {
        if (win) {
            const data = Windows.MapViewOfFile(self.mapping, Windows.read, 0, 0, size) orelse return error.NoMailbox;
            defer _ = Windows.UnmapViewOfFile(data);
            return unpack(a, data[0..size], pid);
        }
        const file = try Posix.open(&self.name, false);
        defer file.close(io);
        if (builtin.os.tag == .linux) {
            const stat = try file.stat(io);
            if (stat.kind != .file or stat.size < 9 or stat.size > size) return error.InvalidTicket;
            const bytes = try a.alloc(u8, @intCast(stat.size));
            defer a.free(bytes);
            if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.InvalidTicket;
            return unpack(a, bytes, pid);
        }
        if ((try file.stat(io)).size < size) return error.InvalidTicket;
        const bytes = try std.posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .SHARED }, file.handle, 0);
        defer std.posix.munmap(bytes);
        return unpack(a, bytes, pid);
    }
};

fn unpack(a: A, data: String, pid: u32) ![]u8 {
    const len = std.mem.readInt(u32, data[4..8], .little);
    if (std.mem.readInt(u32, data[0..4], .little) != pid or len == 0 or len > data.len - 8)
        return error.InvalidTicket;
    return a.dupe(u8, data[8..][0..len]);
}

pub fn publish(a: A, io: std.Io, ticket: String, json: String) !void {
    var parts = std.mem.splitScalar(u8, ticket, ':');
    const name = try nameFor(parts.first());
    const parent = try std.fmt.parseUnsigned(u32, parts.next() orelse return error.InvalidTicket, 10);
    const units = try std.fmt.parseUnsigned(u16, parts.next() orelse return error.InvalidTicket, 10);
    if (parts.next() != null or parent == 0 or win != (units != 0)) return error.InvalidTicket;
    if (!win and std.c.getppid() != parent) return error.InvalidTicket;
    _ = try decode(a, json, &.{}, units);
    const pid: u32 = if (win) Windows.GetCurrentProcessId() else @intCast(std.c.getpid());
    var header: [8]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], pid, .little);
    std.mem.writeInt(u32, header[4..8], @intCast(json.len), .little);
    if (win) {
        const h = Windows.OpenFileMappingA(Windows.write, .FALSE, &name) orelse return error.NoMailbox;
        defer _ = Windows.CloseHandle(h);
        const data = Windows.MapViewOfFile(h, Windows.write, 0, 0, size) orelse return error.NoMailbox;
        defer _ = Windows.UnmapViewOfFile(data);
        @memcpy(data[8..][0..json.len], json);
        @memcpy(data[0..8], &header);
        return;
    }
    // POSIX creates the private mailbox only after approval. The launcher
    // unlinks it on every exit, including a crash during graceful shutdown.
    const file = try Posix.open(&name, true);
    defer file.close(io);
    errdefer Posix.remove(&name);
    if (builtin.os.tag == .linux) {
        try file.writePositionalAll(io, json, 8);
        try file.writePositionalAll(io, &header, 0);
    } else {
        if (std.c.ftruncate(file.handle, size) != 0) return error.NoMailbox;
        const data = try std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, file.handle, 0);
        defer std.posix.munmap(data);
        @memcpy(data[8..][0..json.len], json);
        @memcpy(data[0..8], &header);
    }
}

test "relaunch accepts only a bounded array of UTF-8 strings and preserves the runtime prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = try decode(a, "[\"--uninstall\",\"\",\"--automation\",\"--\"]", &.{ "bun", "main.js" }, 0);
    try std.testing.expectEqualDeep(@as([]const String, &.{ "bun", "main.js", "--uninstall", "", "--automation", "--" }), argv);
    for ([_]String{ "", "null", "{}", "[1]", "[[97]]", "[\"a\\u0000b\"]", "[\"\xff\"]", "[] []" }) |bad| {
        if (decode(a, bad, &.{}, 0)) |_| return error.AcceptedInvalidInput else |_| {}
    }
    const too_many = try a.alloc(u8, 4096 * 3 + 4);
    too_many[0] = '[';
    for (0..4096) |i| @memcpy(too_many[1 + i * 3 ..][0..3], "\"\",");
    @memcpy(too_many[1 + 4096 * 3 ..], "\"\"]");
    try std.testing.expectError(error.InvalidArguments, decode(a, too_many, &.{}, 0));
}

test "relaunch validates the Windows UTF-16 command line including quotes, trailing slashes and terminator" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json =
        \\["🐇","a\\\"","b\\"]
    ;
    // Quoted payload lengths (including a leading space) are 5, 8, 6.
    _ = try decode(arena.allocator(), json, &.{}, 32766 - 19);
    try std.testing.expectError(error.InvalidArguments, decode(arena.allocator(), json, &.{}, 32767 - 19));
}

test "relaunch mailbox rejects mismatched PID, incomplete length and unsafe token" {
    try std.testing.expectError(error.InvalidTicket, nameFor("../../../other/extra.txt"));
    var header: [10]u8 = @splat(0);
    std.mem.writeInt(u32, header[0..4], 17, .little);
    std.mem.writeInt(u32, header[4..8], 9, .little);
    try std.testing.expectError(error.InvalidTicket, unpack(std.testing.allocator, &header, 17));
    std.mem.writeInt(u32, header[4..8], 2, .little);
    try std.testing.expectError(error.InvalidTicket, unpack(std.testing.allocator, &header, 18));
}
