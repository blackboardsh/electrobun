//! Optional, per-owner process supervision. Instantiate only when a trusted
//! host asks for a declared helper. No polling, shell, PATH lookup or log sink.
//! Start, wait, release, shutdown and deinit belong on host workers.
//! Keep the Supervisor at a stable address until deinit; join callers first.
const std = @import("std");
const builtin = @import("builtin");
const sync = @import("synchronization.zig");
const manifest = @import("sidecar_manifest.zig");
const Owner = @import("sidecar_owner.zig");
const Tree = @import("sidecar_process.zig").Tree;
const Registry = @import("streams.zig").Registry;
const Status = @import("api.zig").Status;
const Io = std.Io;
const Child = std.process.Child;
// Zig's Child.Term.exited is u8, but Windows returns a DWORD.
pub const Term = if (builtin.os.tag == .windows) struct {
    exited: u32,
    pub fn success(self: @This()) bool {
        return self.exited == 0;
    }
} else Child.Term;

fn waitWindows(child: Child) ?Term {
    const windows = std.os.windows;
    const kernel32 = struct {
        extern "kernel32" fn WaitForSingleObject(windows.HANDLE, u32) callconv(.winapi) u32;
        extern "kernel32" fn GetExitCodeProcess(windows.HANDLE, *u32) callconv(.winapi) windows.BOOL;
    };
    // The pumps own all three pipes. The dedicated reaper owns the two
    // remaining handles and cancellation uses the separate job handle.
    std.debug.assert(child.stdin == null and child.stdout == null and child.stderr == null);
    const handle = child.id.?;
    defer windows.CloseHandle(handle);
    defer windows.CloseHandle(child.thread_handle);
    if (kernel32.WaitForSingleObject(handle, std.math.maxInt(u32)) != 0) return null;
    var code: u32 = undefined;
    if (!kernel32.GetExitCodeProcess(handle, &code).toBool()) return null;
    return .{ .exited = code };
}

pub const Environment = manifest.Environment;
pub const Output = enum { stdout, stderr };
const String = []const u8;
const capacity = 64 * 1024;
const max_children = 16;

var next_id: std.atomic.Value(u64) = .init(1);
fn newId() !u64 {
    var id = next_id.load(.monotonic);
    while (id != 0) {
        id = next_id.cmpxchgWeak(id, id +% 1, .monotonic, .monotonic) orelse return id;
    }
    return error.HandleExhausted;
}

pub const Supervisor = struct {
    allocator: std.mem.Allocator,
    io: Io,
    owner: u64,
    resources: String,
    streams: Registry,
    lifecycle: sync.Mutex = .init,
    stopped: bool = false,
    paired: if (builtin.os.tag == .windows) void else ?Owner.Client = if (builtin.os.tag == .windows) {} else null,
    mutex: sync.Mutex = .init,
    children: [max_children]?*Instance = @splat(null),

    pub fn init(allocator: std.mem.Allocator, io: Io, resources: String, owner: u64) !Supervisor {
        if (owner == 0 or !std.fs.path.isAbsolute(resources)) return error.InvalidOwner;
        return .{
            .allocator = allocator,
            .io = io,
            .owner = owner,
            .resources = try allocator.dupe(u8, resources),
            .streams = .init(allocator, io),
        };
    }

    pub fn deinit(self: *Supervisor) void {
        self.shutdown(0);
        if (builtin.os.tag != .windows) if (self.paired) |*client| client.deinit();
        self.streams.deinit();
        self.allocator.free(self.resources);
        self.* = undefined;
    }

    /// Starts are serialized with shutdown, never with reads and writes.
    pub fn start(self: *Supervisor, name: String, args: []const String, env: []const Environment) !u64 {
        return self.startJson(name, args, env, "");
    }

    pub fn startJson(self: *Supervisor, name: String, args: []const String, env: []const Environment, request: String) !u64 {
        self.lifecycle.lockUncancelable(self.io);
        defer self.lifecycle.unlock(self.io);
        if (self.stopped) return error.Closed;
        const slot = for (&self.children) |*ptr| {
            if (ptr.* == null) break ptr;
        } else return error.TooManyChildren;

        const instance = try self.allocator.create(Instance);
        errdefer self.allocator.destroy(instance);
        instance.* = .{ .id = try newId(), .supervisor = self };
        errdefer instance.releaseStreams();
        for (&instance.channels) |*channel| {
            if (self.streams.create(self.owner, capacity, channel) != .ok) return error.StreamUnavailable;
        }

        var child = spawn: {
            if (builtin.os.tag != .windows) if (self.paired) |*client| {
                try manifest.resolve(true, self.allocator, self.io, self.resources, name, args, env);
                break :spawn try client.start(request, &instance.control);
            };
            break :spawn try manifest.spawn(self.allocator, self.io, self.resources, name, args, env);
        };
        if (instance.control == null) instance.tree = Tree.init(child) catch |err| {
            // Windows starts suspended; never resume outside a job.
            child.kill(self.io);
            return err;
        };
        errdefer {
            instance.terminate();
            instance.abortStreams();
            instance.pumps.cancel(self.io);
            if (builtin.os.tag == .windows) {
                instance.tree.deinit();
                _ = child.wait(self.io) catch {};
            } else if (instance.control) |fd| {
                inline for (.{ child.stdin, child.stdout, child.stderr }) |pipe| if (pipe) |file| file.close(self.io);
                _ = Owner.wait(fd);
                Owner.close(fd);
            } else _ = instance.tree.finish(&child, self.io);
        }
        inline for (.{ &child.stdin, &child.stdout, &child.stderr }, 0..) |pipe, i| {
            try instance.pumps.concurrent(self.io, if (i == 0) Instance.feed else Instance.drain, .{ instance, pipe.*.?, instance.channels[i] });
            pipe.* = null; // Only the pump now owns this descriptor.
        }
        instance.reaper = try std.Thread.spawn(.{}, Instance.reap, .{ instance, child });
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        slot.* = instance;
        return instance.id;
    }

    fn find(self: *Supervisor, id: u64) ?*Instance {
        for (self.children) |entry| {
            if (entry) |instance| if (instance.id == id) return instance;
        }
        return null;
    }

    fn channelId(self: *Supervisor, id: u64, index: usize) ?u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const instance = self.find(id) orelse return null;
        return instance.channels[index];
    }

    /// Worker-only readiness. Releasing the stream wakes all waiting callers.
    pub fn waitReady(self: *Supervisor, id: u64, channel: u32) Status {
        if (channel > 2) return .invalid_argument;
        const handle = self.channelId(id, channel) orelse return .invalid_handle;
        return if (channel == 0)
            self.streams.waitWritable(self.owner, handle)
        else
            self.streams.waitReadable(self.owner, handle);
    }

    pub fn write(self: *Supervisor, id: u64, bytes: String, transferred: *usize) Status {
        transferred.* = 0;
        const handle = self.channelId(id, 0) orelse return .invalid_handle;
        return self.streams.write(self.owner, handle, bytes, transferred);
    }

    pub fn closeInput(self: *Supervisor, id: u64) Status {
        const handle = self.channelId(id, 0) orelse return .invalid_handle;
        return self.streams.finish(self.owner, handle);
    }

    /// Continue reading each output to .closed even after wait returns.
    pub fn read(self: *Supervisor, id: u64, output: Output, bytes: []u8, transferred: *usize) Status {
        transferred.* = 0;
        const handle = self.channelId(id, if (output == .stdout) 1 else 2) orelse return .invalid_handle;
        return self.streams.read(self.owner, handle, bytes, transferred);
    }

    /// Backpressure is intentional. Drain both outputs while waiting if the
    /// child can produce more than fits in its bounded buffers.
    pub fn wait(self: *Supervisor, id: u64, timeout: Io.Timeout, term: *Term) Status {
        self.mutex.lockUncancelable(self.io);
        const instance = self.find(id) orelse {
            self.mutex.unlock(self.io);
            return .invalid_handle;
        };
        instance.waiters += 1;
        self.mutex.unlock(self.io);
        defer {
            self.mutex.lockUncancelable(self.io);
            instance.waiters -= 1;
            if (instance.waiters == 0) instance.idle.signal(self.io);
            self.mutex.unlock(self.io);
        }
        instance.done.waitTimeout(self.io, timeout) catch |err| return switch (err) {
            error.Timeout => .would_block,
            error.Canceled => .cancelled,
        };
        term.* = instance.term orelse return .failed;
        return .ok;
    }

    /// Force termination and discard buffered data without joining the workers.
    pub fn cancel(self: *Supervisor, id: u64) Status {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const instance = self.find(id) orelse return .invalid_handle;
        instance.abortStreams();
        instance.terminate();
        return .ok;
    }

    pub fn release(self: *Supervisor, id: u64) Status {
        self.lifecycle.lockUncancelable(self.io);
        defer self.lifecycle.unlock(self.io);
        return self.remove(id);
    }

    fn remove(self: *Supervisor, id: u64) Status {
        self.mutex.lockUncancelable(self.io);
        const instance = for (&self.children) |*slot| {
            const item = slot.* orelse continue;
            if (item.id != id) continue;
            slot.* = null;
            break item;
        } else {
            self.mutex.unlock(self.io);
            return .invalid_handle;
        };
        self.mutex.unlock(self.io);
        instance.abortStreams();
        instance.terminate();
        instance.reaper.join();
        instance.pumps.cancel(self.io);
        instance.releaseStreams();
        self.mutex.lockUncancelable(self.io);
        while (instance.waiters != 0) instance.idle.waitUncancelable(self.io, &self.mutex);
        self.mutex.unlock(self.io);
        self.allocator.destroy(instance);
        return .ok;
    }

    /// Only after quit/update approval. Close stdin on all children first,
    /// allowing one shared grace interval, then force cleanup of survivors.
    pub fn shutdown(self: *Supervisor, grace_ms: u32) void {
        self.lifecycle.lockUncancelable(self.io);
        defer self.lifecycle.unlock(self.io);
        self.stopped = true;
        const deadline = timeoutMs(grace_ms).toDeadline(self.io);
        for (self.children) |entry| {
            if (entry) |p| _ = self.closeInput(p.id);
        }
        for (self.children) |entry| {
            if (entry) |p| {
                if (grace_ms != 0) p.done.waitTimeout(self.io, deadline) catch {};
                _ = self.remove(p.id);
            }
        }
    }
};

fn timeoutMs(ms: u32) Io.Timeout {
    return .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(ms) } };
}

const Instance = struct {
    id: u64,
    supervisor: *Supervisor,
    channels: [3]u64 = @splat(0),
    pumps: Io.Group = .init,
    reaper: std.Thread = undefined,
    tree: Tree = undefined,
    control: ?c_int = null,
    tree_mutex: sync.Mutex = .init,
    done: Io.Event = .unset,
    term: ?Term = null,
    waiters: usize = 0,
    idle: sync.Condition = .init,

    fn abortStreams(self: *Instance) void {
        const s = self.supervisor;
        for (self.channels) |handle| s.streams.discard(s.owner, handle, .cancelled);
    }

    fn releaseStreams(self: *Instance) void {
        const s = self.supervisor;
        for (self.channels) |handle| {
            if (handle != 0) _ = s.streams.release(s.owner, handle);
        }
    }

    fn terminate(self: *Instance) void {
        const io = self.supervisor.io;
        self.tree_mutex.lockUncancelable(io);
        defer self.tree_mutex.unlock(io);
        if (self.done.isSet()) return;
        if (builtin.os.tag != .windows) if (self.control) |fd| return Owner.cancel(fd);
        self.tree.terminate();
    }

    fn reap(self: *Instance, spawned: Child) void {
        var child = spawned;
        const s = self.supervisor;
        var owned = true;
        if (builtin.os.tag == .windows) {
            self.term = waitWindows(child);
        } else if (self.control) |fd| {
            self.term = Owner.wait(fd);
        } else {
            self.tree.observe(.wait) catch |err| {
                owned = err != error.NotOwned;
            };
        }
        self.tree_mutex.lockUncancelable(s.io);
        defer self.tree_mutex.unlock(s.io);
        if (builtin.os.tag == .windows) {
            self.tree.deinit();
        } else if (self.control) |fd| {
            Owner.close(fd);
        } else if (owned) {
            self.tree.terminate();
            self.term = self.tree.finish(&child, s.io);
        }
        // The child can exit before the host calls closeInput. End stdin as
        // EOF so closing stays idempotent, without retaining undeliverable data.
        s.streams.discard(s.owner, self.channels[0], .closed);
        self.done.set(s.io);
    }

    fn feed(self: *Instance, file: Io.File, handle: u64) void {
        const s = self.supervisor;
        defer file.close(s.io);
        var buf: [8192]u8 = undefined;
        while (s.streams.waitReadable(s.owner, handle) == .ok) {
            var n: usize = 0;
            if (s.streams.read(s.owner, handle, &buf, &n) != .ok) return;
            file.writeStreamingAll(s.io, buf[0..n]) catch {
                _ = s.streams.cancel(s.owner, handle);
                return;
            };
        }
    }

    fn drain(self: *Instance, file: Io.File, handle: u64) void {
        const s = self.supervisor;
        defer file.close(s.io);
        defer _ = s.streams.finish(s.owner, handle);
        var buf: [8192]u8 = undefined;
        while (true) {
            const len = file.readStreaming(s.io, &.{&buf}) catch |err| {
                if (err != error.EndOfStream) _ = s.streams.cancel(s.owner, handle);
                return;
            };
            if (len == 0) return;
            var offset: usize = 0;
            while (offset < len) {
                if (s.streams.waitWritable(s.owner, handle) != .ok) return;
                var n: usize = 0;
                if (s.streams.write(s.owner, handle, buf[offset..len], &n) != .ok) return;
                offset += n;
            }
        }
    }
};

test "a nonexistent declaration fails before registering children" {
    var s = try Supervisor.init(std.testing.allocator, std.testing.io, if (builtin.os.tag == .windows) "C:/Temp" else "/tmp", 42);
    defer s.deinit();
    try std.testing.expectError(error.InvalidName, s.start("../unregistered", &.{}, &.{}));
}

fn collect(s: *Supervisor, id: u64, output: Output, expected: String) !void {
    var buf: [128]u8 = undefined;
    var offset: usize = 0;
    for (0..5000) |_| {
        var n: usize = 0;
        switch (s.read(id, output, &buf, &n)) {
            .ok => {
                try std.testing.expect(offset + n <= expected.len);
                try std.testing.expectEqualSlices(u8, expected[offset..][0..n], buf[0..n]);
                offset += n;
            },
            .would_block => try Io.sleep(s.io, .fromMilliseconds(1), .awake),
            .closed => return std.testing.expectEqual(expected.len, offset),
            else => return error.OutputFailed,
        }
    }
    return error.OutputTimeout;
}

// zig build-exe sidecar_fixture.zig -lc -O ReleaseSmall
// ELECTROBUN_SIDECAR_FIXTURE="$PWD/sidecar_fixture" zig test sidecar.zig sidecar_spawn.c sidecar_owner.c -lc
// Omit the C source on Windows.
test "supervised process policy, binary stdio, independent instances and forced cleanup" {
    const t = std.testing;
    const fixture = t.environ.getAlloc(t.allocator, "ELECTROBUN_SIDECAR_FIXTURE") catch |err| {
        if (err == error.EnvironmentVariableNotFound) return error.SkipZigTest;
        return err;
    };
    defer t.allocator.free(fixture);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const path = "reader/bin/tool 📘.exe";
    try tmp.dir.createDirPath(t.io, "sidecars/reader/bin");
    try Io.Dir.cwd().copyFile(fixture, tmp.dir, "sidecars/" ++ path, t.io, .{});
    try tmp.dir.writeFile(t.io, .{ .sub_path = "sidecars/sidecars.json", .data =
        \\{"schemaVersion":1,"target":"
    ++ manifest.target ++
        \\","sidecars":{"reader":{"runtime":"binary","executable":"reader/bin/tool 📘.exe","launch":{"allowArgs":true,"env":["READER_MODE"]}},"other":{"runtime":"binary","executable":"other/tool.exe","launch":{"allowArgs":false,"env":[]}}}}
    });
    var s = try Supervisor.init(t.allocator, t.io, root, 1);
    defer s.deinit();
    var foreign = try Supervisor.init(t.allocator, t.io, root, 2);
    defer foreign.deinit();
    try t.expectError(error.UndeclaredSidecar, s.start("unknown", &.{}, &.{}));
    try t.expectError(error.ArgumentsDenied, s.start("other", &.{"x"}, &.{}));
    try t.expectError(error.FileNotFound, s.start("other", &.{}, &.{}));
    try t.expectError(error.EnvironmentDenied, s.start("reader", &.{}, &.{.{ .name = "PATH", .value = "no" }}));
    try t.expectError(error.InvalidArgument, s.start("reader", &.{"x\x00y"}, &.{}));
    const arg = "foo & $HOME \"hello world\" 📘";
    const a = try s.start("reader", &.{arg}, &.{.{ .name = "READER_MODE", .value = "ok" }});
    const b = try s.start("reader", &.{"flood"}, &.{});
    try t.expect(a != b);
    try t.expectEqual(Status.invalid_handle, foreign.cancel(a));
    var n: usize = 99;
    var term: Term = undefined;
    try t.expectEqual(Status.would_block, s.wait(a, timeoutMs(10), &term));
    try t.expectEqual(Status.ok, s.write(a, "a\x00b", &n));
    try t.expectEqual(@as(usize, 3), n);
    try t.expectEqual(Status.ok, s.closeInput(a));
    try t.expectEqual(Status.ok, s.wait(a, timeoutMs(5000), &term));
    try t.expectEqual(@as(u8, 17), term.exited);
    try collect(&s, a, .stdout, "a\x00b");
    try collect(&s, a, .stderr, arg ++ "ok");
    try t.expectEqual(Status.ok, s.release(a));
    try t.expectEqual(Status.invalid_handle, s.write(a, "x", &n));
    try t.expectEqual(@as(usize, 0), n);
    try t.expectEqual(Status.would_block, s.wait(b, timeoutMs(50), &term));
    try t.expectEqual(Status.ok, s.cancel(b));
    try t.expectEqual(Status.ok, s.wait(b, timeoutMs(5000), &term));
    try t.expect(!term.success());
    try t.expectEqual(Status.ok, s.release(b));
    const nested = try s.start("reader", &.{"nested"}, &.{});
    try t.expectEqual(Status.ok, s.wait(nested, timeoutMs(5000), &term));
    try t.expectEqual(@as(u8, 19), term.exited);
    try t.expectEqual(Status.ok, s.closeInput(nested));
    try t.expectEqual(Status.closed, s.write(nested, "late", &n));
    try collect(&s, nested, .stderr, "spawned");
    try t.expectEqual(Status.ok, s.release(nested));

    // A small output can already be at EOF before cancellation. Synchronize
    // with the producer to exercise that ordering without a timing assumption.
    const finished = try s.start("reader", &.{"discard me"}, &.{});
    try t.expectEqual(Status.ok, s.closeInput(finished));
    try t.expectEqual(Status.ok, s.wait(finished, timeoutMs(5000), &term));
    try s.find(finished).?.pumps.await(s.io);
    try t.expectEqual(Status.ok, s.waitReady(finished, 2));
    try t.expectEqual(Status.ok, s.cancel(finished));
    var buf: [16]u8 = undefined;
    try t.expectEqual(Status.closed, s.read(finished, .stderr, &buf, &n));
    try t.expectEqual(0, n);
    try t.expectEqual(Status.ok, s.release(finished));

    const c = try s.start("reader", &.{"flood"}, &.{});
    s.shutdown(20);
    try t.expectEqual(Status.invalid_handle, s.release(c));
    try t.expectError(error.Closed, s.start("reader", &.{}, &.{}));
}

test "Windows supplies SystemRoot only to Cottontail and honors a declared override" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const t = std.testing;
    const fixture = t.environ.getAlloc(t.allocator, "ELECTROBUN_SIDECAR_FIXTURE") catch |err| {
        if (err == error.EnvironmentVariableNotFound) return error.SkipZigTest;
        return err;
    };
    defer t.allocator.free(fixture);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const resources = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(resources);
    try tmp.dir.createDirPath(t.io, "sidecars/_runtimes");
    try Io.Dir.cwd().copyFile(fixture, tmp.dir, "sidecars/_runtimes/report.exe", t.io, .{});
    inline for (.{ "cotton", "control" }) |name| {
        try tmp.dir.createDirPath(t.io, "sidecars/" ++ name);
        try tmp.dir.writeFile(t.io, .{ .sub_path = "sidecars/" ++ name ++ "/report-system-root.js", .data = "" });
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = "sidecars/sidecars.json", .data =
        \\{"schemaVersion":1,"target":"
    ++ manifest.target ++
        \\","sidecars":{
        \\ "cotton":{"runtime":"cottontail","executable":"_runtimes/report.exe","entrypoint":"cotton/report-system-root.js","launch":{"allowArgs":false,"env":["SYSTEMROOT"]}},
        \\ "control":{"runtime":"bun","executable":"_runtimes/report.exe","entrypoint":"control/report-system-root.js","launch":{"allowArgs":false,"env":[]}}}}
    });
    var s = try Supervisor.init(t.allocator, t.io, resources, 1);
    defer s.deinit();
    const root = try @import("sidecar_windows.zig").systemRoot(t.allocator);
    defer t.allocator.free(root);
    try t.expect(std.fs.path.isAbsolute(root));
    const override = try std.mem.concat(t.allocator, u8, &.{ root, "\\" });
    defer t.allocator.free(override);
    for ([_]struct { name: String, env: []const Environment = &.{}, expected: String }{
        .{ .name = "control", .expected = "<absent>" },
        .{ .name = "cotton", .expected = root },
        .{ .name = "cotton", .env = &.{.{ .name = "SYSTEMROOT", .value = override }}, .expected = override },
    }) |case| {
        const id = try s.start(case.name, &.{}, case.env);
        var term: Term = undefined;
        try t.expectEqual(Status.ok, s.wait(id, timeoutMs(5000), &term));
        try t.expect(term.success());
        try collect(&s, id, .stdout, case.expected);
        try t.expectEqual(Status.ok, s.release(id));
    }
}

test "POSIX external child reaping leaves no status or stale process group ownership" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var s = try Supervisor.init(t.allocator, t.io, "/tmp", 1);
    defer s.deinit();
    var instance = Instance{ .id = 1, .supervisor = &s };
    try t.expectEqual(Status.ok, s.streams.create(s.owner, capacity, &instance.channels[0]));
    defer instance.releaseStreams();
    const options = std.process.SpawnOptions{ .argv = &.{"/usr/bin/true"}, .pgid = 0 };
    var child = try std.process.spawn(t.io, options);
    instance.tree = try Tree.init(child);
    const stale = child;
    _ = try child.wait(t.io); // A host SIGCHLD handler got there first.
    try t.expectError(error.NotOwned, instance.tree.observe(.probe));
    instance.reap(stale);
    try t.expect(instance.done.isSet());
    try t.expect(instance.term == null);
    try t.expectEqual(Status.closed, s.streams.waitWritable(s.owner, instance.channels[0]));

    // A host can also reap between observing WNOWAIT and final cleanup.
    var pending = try std.process.spawn(t.io, .{ .argv = options.argv, .pgid = 0, .stdin = .pipe });
    const group = try Tree.init(pending);
    try group.observe(.wait);
    const pipe = pending.stdin.?.handle;
    // Simulate a process-wide waiter that knows nothing about our pipes.
    try t.expectEqual(pending.id.?, std.c.waitpid(pending.id.?, null, 0));
    try t.expect(group.finish(&pending, t.io) == null);
    try t.expect(pending.id == null and pending.stdin == null);
    try t.expectEqual(std.c.E.BADF, std.posix.errno(std.c.fcntl(pipe, std.c.F.GETFD, @as(c_int, 0))));
}
