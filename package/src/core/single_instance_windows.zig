//! A single local named pipe is both the election lock and the transport.
//! The pipe lives until stop joins its worker. Idle primaries block in a
//! kernel wait and allocate request storage only while serving a launch.
const std = @import("std");
const Status = @import("api.zig").Status;
const win = std.os.windows;
const Handle = win.HANDLE;
const Allocator = std.mem.Allocator;
const Receive = *const fn (*anyopaque, []const u8) Status;

const limit = 280 * 1024;
const timeout_ms = 5000;
const infinite = std.math.maxInt(u32);
const overlapped_flag = 0x40000000;
const Wide = [*:0]const u16;

const Overlapped = extern struct {
    internal: usize = 0,
    transferred: usize = 0,
    offset: u64 = 0,
    event: Handle,
};

extern "kernel32" fn CreateNamedPipeW(Wide, u32, u32, u32, u32, u32, u32, *win.SECURITY_ATTRIBUTES) callconv(.winapi) Handle;
extern "kernel32" fn ConnectNamedPipe(Handle, *Overlapped) callconv(.winapi) i32;
extern "kernel32" fn DisconnectNamedPipe(Handle) callconv(.winapi) i32;
extern "kernel32" fn WaitNamedPipeW(Wide, u32) callconv(.winapi) i32;
extern "kernel32" fn GetNamedPipeServerProcessId(Handle, *u32) callconv(.winapi) i32;
extern "kernel32" fn CreateFileW(Wide, u32, u32, ?*win.SECURITY_ATTRIBUTES, u32, u32, ?Handle) callconv(.winapi) Handle;
extern "kernel32" fn ReadFile(Handle, [*]u8, u32, ?*u32, *Overlapped) callconv(.winapi) i32;
extern "kernel32" fn WriteFile(Handle, [*]const u8, u32, ?*u32, ?*Overlapped) callconv(.winapi) i32;
extern "kernel32" fn GetOverlappedResult(Handle, *Overlapped, *u32, i32) callconv(.winapi) i32;
extern "kernel32" fn CancelIoEx(Handle, *Overlapped) callconv(.winapi) i32;
extern "kernel32" fn CreateEventW(?*win.SECURITY_ATTRIBUTES, i32, i32, ?Wide) callconv(.winapi) ?Handle;
extern "kernel32" fn SetEvent(Handle) callconv(.winapi) i32;
extern "kernel32" fn ResetEvent(Handle) callconv(.winapi) i32;
extern "kernel32" fn WaitForMultipleObjects(u32, [*]const Handle, i32, u32) callconv(.winapi) u32;
extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn LocalFree(*anyopaque) callconv(.winapi) ?*anyopaque;
extern "advapi32" fn OpenProcessToken(Handle, u32, *Handle) callconv(.winapi) i32;
extern "advapi32" fn GetTokenInformation(Handle, u32, *anyopaque, u32, *u32) callconv(.winapi) i32;
extern "advapi32" fn ConvertSidToStringSidW(*anyopaque, *[*:0]u16) callconv(.winapi) i32;
extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW(Wide, u32, **anyopaque, ?*u32) callconv(.winapi) i32;
extern "advapi32" fn GetSecurityInfo(Handle, u32, u32, *?*anyopaque, ?*?*anyopaque, ?*?*anyopaque, ?*?*anyopaque, **anyopaque) callconv(.winapi) u32;
extern "advapi32" fn EqualSid(*anyopaque, *anyopaque) callconv(.winapi) i32;

const Endpoint = struct {
    name: Wide,
    sid: *anyopaque,
    descriptor: *anyopaque,

    /// Keep the token buffer in the election's scratch arena: TOKEN_USER
    /// contains a pointer into the buffer returned by GetTokenInformation.
    fn init(a: Allocator, key: *const [32]u8) !Endpoint {
        var token: Handle = undefined;
        if (OpenProcessToken(win.current_process, 8, &token) == 0) return error.TokenUnavailable;
        defer win.CloseHandle(token);
        var size: u32 = 0;
        const user = try a.create([16]usize);
        if (GetTokenInformation(token, 1, user, @sizeOf(@TypeOf(user.*)), &size) == 0) return error.TokenUnavailable;
        const sid: *anyopaque = @ptrFromInt(user[0]);
        var session: u32 = undefined;
        if (GetTokenInformation(token, 12, &session, @sizeOf(u32), &size) == 0) return error.TokenUnavailable;
        var sid_text: [*:0]u16 = undefined;
        if (ConvertSidToStringSidW(sid, &sid_text) == 0) return error.TokenUnavailable;
        defer _ = LocalFree(sid_text);
        const owner = try std.unicode.wtf16LeToWtf8Alloc(a, std.mem.span(sid_text));
        const name = try std.fmt.allocPrint(a, "\\\\.\\pipe\\Electrobun.Instance.{d}.{s}.{x}", .{ session, owner, key });
        const sddl = try std.fmt.allocPrint(a, "O:{s}D:P(A;;GA;;;{s})", .{ owner, owner });
        const path = try std.unicode.utf8ToUtf16LeAllocZ(a, name);
        var descriptor: *anyopaque = undefined;
        if (ConvertStringSecurityDescriptorToSecurityDescriptorW(try std.unicode.utf8ToUtf16LeAllocZ(a, sddl), 1, &descriptor, null) == 0) return error.SecurityDescriptor;
        return .{ .name = path, .sid = sid, .descriptor = descriptor };
    }

    fn create(self: Endpoint) !?Handle {
        var attributes: win.SECURITY_ATTRIBUTES = .{
            .nLength = @sizeOf(win.SECURITY_ATTRIBUTES),
            .lpSecurityDescriptor = self.descriptor,
            .bInheritHandle = .FALSE,
        };
        // PIPE_ACCESS_DUPLEX | FILE_FLAG_FIRST_PIPE_INSTANCE, byte mode,
        // PIPE_REJECT_REMOTE_CLIENTS. Never take over another live server.
        const pipe = CreateNamedPipeW(self.name, overlapped_flag | 0x00080003, 8, 1, 4096, 16384, timeout_ms, &attributes);
        if (pipe != win.INVALID_HANDLE_VALUE) return pipe;
        return switch (win.GetLastError()) {
            .ACCESS_DENIED, .PIPE_BUSY => null,
            else => error.PipeCreationFailed,
        };
    }

    fn owns(self: Endpoint, pipe: Handle) bool {
        var owner: ?*anyopaque = null;
        var sd: *anyopaque = undefined;
        // SE_KERNEL_OBJECT, OWNER_SECURITY_INFORMATION. An attacker could
        // have pre-created the pipe, so verify before writing even the length.
        if (GetSecurityInfo(pipe, 6, 1, &owner, null, null, null, &sd) != 0) return false;
        defer _ = LocalFree(sd);
        return EqualSid(owner orelse return false, self.sid) != 0;
    }
};

fn remaining(deadline: u64) u32 {
    return @intCast(@min(timeout_ms, deadline -| GetTickCount64()));
}

const Connection = struct {
    pipe: Handle,
    event: Handle,
    stop: ?Handle = null,
    deadline: u64,

    fn begin(self: Connection) !Overlapped {
        if (self.stop) |stop| if (WaitForSingleObject(stop, 0) == 0) return error.Stopped;
        if (ResetEvent(self.event) == 0) return error.EventFailed;
        return .{ .event = self.event };
    }

    fn finish(self: Connection, op: *Overlapped, pending: bool, wait: u32) !u32 {
        var n: u32 = 0;
        if (pending) {
            const ready = if (self.stop) |stop|
                WaitForMultipleObjects(2, &.{ stop, self.event }, 0, wait) == 1
            else
                WaitForSingleObject(self.event, wait) == 0;
            if (!ready) {
                // A cancellation request alone does not release the kernel's
                // references to the OVERLAPPED and the caller's buffer.
                _ = CancelIoEx(self.pipe, op);
                _ = GetOverlappedResult(self.pipe, op, &n, 1);
                return error.Interrupted;
            }
        }
        if (GetOverlappedResult(self.pipe, op, &n, 0) == 0) return error.Disconnected;
        return n;
    }

    fn accept(self: Connection) !void {
        var op = try self.begin();
        if (ConnectNamedPipe(self.pipe, &op) != 0) return;
        switch (win.GetLastError()) {
            .PIPE_CONNECTED => return,
            .IO_PENDING => _ = try self.finish(&op, true, infinite),
            .NO_DATA => return error.Disconnected,
            else => return error.AcceptFailed,
        }
    }

    fn transfer(self: Connection, comptime direction: enum { read, write }, bytes: if (direction == .read) []u8 else []const u8) !void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const wait = remaining(self.deadline);
            if (wait == 0) return error.Interrupted;
            var op = try self.begin();
            const len: u32 = @intCast(bytes.len - offset);
            const result = if (direction == .read)
                ReadFile(self.pipe, bytes[offset..].ptr, len, null, &op)
            else
                WriteFile(self.pipe, bytes[offset..].ptr, len, null, &op);
            if (result == 0 and win.GetLastError() != .IO_PENDING) return error.Disconnected;
            const n = try self.finish(&op, result == 0, wait);
            if (n == 0) return error.Disconnected;
            offset += n;
        }
    }

    fn exchange(self: Connection, frame: []const u8) !Status {
        var word: [4]u8 = undefined;
        std.mem.writeInt(u32, &word, @intCast(frame.len), .little);
        try self.transfer(.write, &word);
        try self.transfer(.write, frame);
        try self.transfer(.read, &word);
        return std.enums.fromInt(Status, std.mem.readInt(u32, &word, .little)) orelse .failed;
    }
};

pub const Transport = struct {
    allocator: Allocator,
    listener: Connection,
    context: *anyopaque,
    receive: Receive,
    thread: std.Thread,

    pub fn elect(self: *Transport, allocator: Allocator, _: std.Io, key: *const [32]u8, context: *anyopaque, receive: Receive, frame: []const u8) !?Status {
        if (frame.len == 0 or frame.len > limit) return .invalid_argument;
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const endpoint = try Endpoint.init(scratch.allocator(), key);
        defer _ = LocalFree(endpoint.descriptor);
        const event = CreateEventW(null, 1, 0, null) orelse return error.EventFailed;
        var owns_event = true;
        defer if (owns_event) win.CloseHandle(event);
        const deadline = GetTickCount64() + timeout_ms;
        var original: ?u32 = null;
        while (remaining(deadline) != 0) {
            if (original == null) {
                if (try endpoint.create()) |pipe| {
                    errdefer win.CloseHandle(pipe);
                    const wake = CreateEventW(null, 1, 0, null) orelse return error.EventFailed;
                    errdefer win.CloseHandle(wake);
                    self.* = .{
                        .allocator = allocator,
                        .listener = .{ .pipe = pipe, .event = event, .stop = wake, .deadline = 0 },
                        .context = context,
                        .receive = receive,
                        .thread = undefined,
                    };
                    // The decoder uses 64 KiB for argument slices. Keep margin
                    // for Core callbacks without Zig's default 16 MiB stack.
                    self.thread = try std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, listen, .{self});
                    owns_event = false;
                    return null;
                }
            }
            // OPEN_EXISTING, SECURITY_SQOS_PRESENT | SECURITY_ANONYMOUS.
            // The receiving process must not be able to impersonate us.
            const pipe = CreateFileW(endpoint.name, 0xc0000000, 0, null, 3, overlapped_flag | 0x00100000, null);
            if (pipe == win.INVALID_HANDLE_VALUE) {
                switch (win.GetLastError()) {
                    .PIPE_BUSY => {
                        const wait = remaining(deadline);
                        if (wait == 0) return .would_block;
                        if (WaitNamedPipeW(endpoint.name, wait) == 0) switch (win.GetLastError()) {
                            .FILE_NOT_FOUND => if (original != null) return .failed,
                            .SEM_TIMEOUT => return .would_block,
                            else => return error.WaitFailed,
                        };
                    },
                    .FILE_NOT_FOUND => if (original != null) return .failed,
                    .ACCESS_DENIED => return .denied,
                    else => return error.PipeOpenFailed,
                }
                continue;
            }
            defer win.CloseHandle(pipe);
            if (!endpoint.owns(pipe)) return .denied;
            var pid: u32 = undefined;
            if (GetNamedPipeServerProcessId(pipe, &pid) == 0) return .failed;
            if (original) |expected| if (expected != pid) return .failed;
            const client = Connection{ .pipe = pipe, .event = event, .deadline = deadline };
            return client.exchange(frame) catch {
                // The original listener may have queued this token before an
                // ACK was lost. Never elect or replay to a different process.
                if (original != null) return .failed;
                original = pid;
                continue;
            };
        }
        return .would_block;
    }

    pub fn stop(self: *Transport) void {
        _ = SetEvent(self.listener.stop.?);
        self.thread.join();
        win.CloseHandle(self.listener.pipe);
        win.CloseHandle(self.listener.event);
        win.CloseHandle(self.listener.stop.?);
    }

    fn listen(self: *Transport) void {
        while (true) {
            self.listener.accept() catch |err| {
                if (err != error.Disconnected) return;
                _ = DisconnectNamedPipe(self.listener.pipe);
                continue;
            };
            defer _ = DisconnectNamedPipe(self.listener.pipe);
            self.listener.deadline = GetTickCount64() + timeout_ms;
            self.serve() catch continue;
        }
    }

    fn serve(self: *Transport) !void {
        const conn = self.listener;
        var word: [4]u8 = undefined;
        try conn.transfer(.read, &word);
        const len = std.mem.readInt(u32, &word, .little);
        if (len == 0 or len > limit) return;
        const frame = try self.allocator.alloc(u8, len);
        defer self.allocator.free(frame);
        try conn.transfer(.read, frame);
        const status = self.receive(self.context, frame);
        std.mem.writeInt(u32, &word, @backingInt(status), .little);
        try conn.transfer(.write, &word);
        // DisconnectNamedPipe discards unread bytes. Wait for the client's
        // close instead of using FlushFileBuffers, which can block forever.
        try conn.transfer(.read, word[0..1]);
    }
};

const Fixture = struct {
    count: usize = 0,
    expected: []const u8,

    fn receive(ctx: *anyopaque, frame: []const u8) Status {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        self.count += 1;
        return if (std.mem.eql(u8, self.expected, frame)) .ok else .invalid_argument;
    }
};

test "Windows single instance forwards full frames, propagates status and releases election" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var key: [32]u8 = undefined;
    io.random(&key);
    const frame = try a.alloc(u8, limit);
    defer a.free(frame);
    io.random(frame);
    var fixture = Fixture{ .expected = frame };
    var primary: Transport = undefined;
    var other: Transport = undefined;
    for (0..2) |i| {
        try std.testing.expectEqual(null, try primary.elect(a, io, &key, &fixture, Fixture.receive, frame));
        {
            defer primary.stop();
            try std.testing.expectEqual(Status.ok, (try other.elect(a, io, &key, &fixture, Fixture.receive, frame)).?);
            try std.testing.expectEqual(Status.invalid_argument, (try other.elect(a, io, &key, &fixture, Fixture.receive, "unexpected")).?);
        }
        try std.testing.expectEqual(2 * (i + 1), fixture.count);
    }
}

test "Windows single instance cancels blocked reads on shutdown" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var key: [32]u8 = undefined;
    io.random(&key);
    var fixture = Fixture{ .expected = "a" };
    var primary: Transport = undefined;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const endpoint = try Endpoint.init(scratch.allocator(), &key);
    defer _ = LocalFree(endpoint.descriptor);
    try std.testing.expectEqual(null, try primary.elect(a, io, &key, &fixture, Fixture.receive, "a"));
    const stalled = CreateFileW(endpoint.name, 0xc0000000, 0, null, 3, 0x00100000, null);
    if (stalled == win.INVALID_HANDLE_VALUE) {
        primary.stop();
        return error.OpenFailed;
    }
    defer win.CloseHandle(stalled);
    var written: u32 = 0;
    const ok = WriteFile(stalled, "x", 1, &written, null);
    const start = GetTickCount64();
    primary.stop();
    try std.testing.expect(ok != 0);
    try std.testing.expect(GetTickCount64() - start < 2000);
    try std.testing.expectEqual(0, fixture.count);
}

test "Windows single instance rejects an oversized prefix and serves simultaneous launches" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var key: [32]u8 = undefined;
    io.random(&key);
    var fixture = Fixture{ .expected = "launch" };
    var primary: Transport = undefined;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const endpoint = try Endpoint.init(scratch.allocator(), &key);
    defer _ = LocalFree(endpoint.descriptor);
    try std.testing.expectEqual(null, try primary.elect(a, io, &key, &fixture, Fixture.receive, "launch"));
    const Client = struct {
        status: Status = .failed,
        fn run(self: *@This(), id: *const [32]u8, ctx: *Fixture) void {
            var other: Transport = undefined;
            const result = other.elect(std.testing.allocator, std.testing.io, id, ctx, Fixture.receive, "launch") catch return;
            if (result) |status| self.status = status else other.stop();
        }
    };
    var clients: [8]Client = @splat(.{});
    {
        defer primary.stop();
        {
            const invalid = CreateFileW(endpoint.name, 0xc0000000, 0, null, 3, 0x00100000, null);
            try std.testing.expect(invalid != win.INVALID_HANDLE_VALUE);
            defer win.CloseHandle(invalid);
            var written: u32 = 0;
            try std.testing.expect(WriteFile(invalid, &.{ 255, 255, 255, 255 }, 4, &written, null) != 0);
        }
        var threads: [clients.len]std.Thread = undefined;
        var launched: usize = 0;
        defer for (threads[0..launched]) |thread| thread.join();
        for (&clients) |*client| {
            threads[launched] = try std.Thread.spawn(.{}, Client.run, .{ client, &key, &fixture });
            launched += 1;
        }
    }
    for (clients) |client| try std.testing.expectEqual(Status.ok, client.status);
    try std.testing.expectEqual(clients.len, fixture.count);
}
